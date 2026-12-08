package erebruspq

import (
	"bufio"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"syscall"

	"filippo.io/age"
)

// Errors returned by the file functions. They are fixed strings: no path,
// file name, key or plaintext is ever placed in one.
var (
	ErrCancelled    = errors.New("erebruspq: operation cancelled")
	ErrNoRecipients = errors.New("erebruspq: no recipients")
	ErrIdentity     = errors.New("erebruspq: identity is not an age hybrid secret key")
	ErrGenerate     = errors.New("erebruspq: identity generation failed")
	ErrInput        = errors.New("erebruspq: cannot read the input file")
	ErrOutput       = errors.New("erebruspq: cannot write the output file")
	ErrEncrypt      = errors.New("erebruspq: encryption failed")
	// ErrDecrypt covers every way a sealed file can fail to open: not
	// addressed to this identity, truncated, altered, or not an age file.
	ErrDecrypt = errors.New("erebruspq: the file could not be decrypted and authenticated")
)

// ageHeader starts every binary age v1 file.
const ageHeader = "age-encryption.org/v1\n"

// copyBuffer is the streaming buffer size. age itself works in 64 KiB chunks.
const copyBuffer = 64 << 10

// Identity is a device's hybrid key pair. Secret stays in OS secure storage on
// the device that generated it; Recipient is what the device shares when it
// pairs.
type Identity struct {
	Secret    string
	Recipient string
}

// GenerateIdentity makes a new hybrid identity.
func GenerateIdentity() (*Identity, error) {
	id, err := age.GenerateHybridIdentity()
	if err != nil {
		return nil, ErrGenerate
	}
	return &Identity{Secret: id.String(), Recipient: id.Recipient().String()}, nil
}

// RecipientOf returns the recipient for a stored identity secret, so a device
// can show its own fingerprint without storing the recipient separately.
func RecipientOf(identitySecret string) (string, error) {
	id, err := age.ParseHybridIdentity(strings.TrimSpace(identitySecret))
	if err != nil {
		return "", ErrIdentity
	}
	return id.Recipient().String(), nil
}

// Fingerprint returns the short form of a recipient that two people compare
// when they pair: six groups of five digits (about 100 bits). It is computed
// over the canonical recipient, so case and surrounding space do not matter.
func Fingerprint(recipient string) (string, error) {
	r, err := parseRecipient(recipient)
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256([]byte("erebrus-fingerprint-v1\n" + r.String()))
	groups := make([]string, 6)
	for i := range groups {
		var b [8]byte
		copy(b[3:], sum[i*5:i*5+5])
		groups[i] = fmt.Sprintf("%05d", binary.BigEndian.Uint64(b[:])%100000)
	}
	return strings.Join(groups, " "), nil
}

// parseRecipient accepts a hybrid recipient in either case (a QR code may
// carry it upper-cased) with surrounding space, and nothing else.
func parseRecipient(s string) (*age.HybridRecipient, error) {
	s = strings.ToLower(strings.TrimSpace(s))
	if !strings.HasPrefix(s, hybridRecipientPrefix) {
		return nil, ErrRecipient
	}
	r, err := age.ParseHybridRecipient(s)
	if err != nil {
		return nil, ErrRecipient
	}
	return r, nil
}

// Operation lets the caller cancel a running EncryptFile or DecryptFile from
// another thread. A nil *Operation cannot be cancelled.
type Operation struct {
	cancelled atomic.Bool
}

// NewOperation returns a fresh, uncancelled operation.
func NewOperation() *Operation { return &Operation{} }

// Cancel stops the operation at its next read. The partial output is deleted.
func (o *Operation) Cancel() {
	if o != nil {
		o.cancelled.Store(true)
	}
}

// Cancelled reports whether Cancel was called.
func (o *Operation) Cancelled() bool { return o != nil && o.cancelled.Load() }

// IsSealed reports whether the file at path starts with the age v1 header.
func IsSealed(path string) (bool, error) {
	f, err := os.Open(path)
	if err != nil {
		return false, ErrInput
	}
	defer f.Close()
	head := make([]byte, len(ageHeader))
	n, err := io.ReadFull(f, head)
	if err != nil && !errors.Is(err, io.ErrUnexpectedEOF) && !errors.Is(err, io.EOF) {
		return false, ErrInput
	}
	return string(head[:n]) == ageHeader, nil
}

// EncryptFile seals inPath to every recipient (one per line in recipients)
// and writes the age file to outPath. Only hybrid recipients are accepted;
// age refuses to mix them with classical ones. The input is streamed, never
// held in memory, and outPath appears only once the whole file is written.
func EncryptFile(op *Operation, inPath, outPath, recipients string) error {
	var rs []age.Recipient
	for _, line := range strings.Split(recipients, "\n") {
		if strings.TrimSpace(line) == "" {
			continue
		}
		r, err := parseRecipient(line)
		if err != nil {
			return err
		}
		rs = append(rs, r)
	}
	if len(rs) == 0 {
		return ErrNoRecipients
	}
	in, err := os.Open(inPath)
	if err != nil {
		return ErrInput
	}
	defer in.Close()

	return writeAtomically(outPath, func(out io.Writer) error {
		w, err := age.Encrypt(out, rs...)
		if err != nil {
			return ErrEncrypt
		}
		if err := copyCancellable(op, w, in, ErrInput, ErrOutput); err != nil {
			return err
		}
		if err := w.Close(); err != nil {
			return ErrOutput
		}
		return nil
	})
}

// DecryptFile opens the age file at inPath with identitySecret and writes the
// plaintext to outPath. The plaintext is written to a temporary file in
// privateDir, a directory only this app can read (its cache directory, say),
// and moved to outPath only after the whole stream, including its final
// chunk, has authenticated, so no unauthenticated plaintext ever sits where
// other apps can see it. On any error or cancel the partial output is deleted
// and outPath is left untouched.
func DecryptFile(op *Operation, inPath, outPath, privateDir, identitySecret string) error {
	if privateDir == "" {
		return ErrOutput
	}
	id, err := age.ParseHybridIdentity(strings.TrimSpace(identitySecret))
	if err != nil {
		return ErrIdentity
	}
	in, err := os.Open(inPath)
	if err != nil {
		return ErrInput
	}
	defer in.Close()

	r, err := age.Decrypt(bufio.NewReaderSize(in, copyBuffer), id)
	if err != nil {
		return ErrDecrypt
	}
	return writeVia(privateDir, outPath, func(out io.Writer) error {
		// A read error here is a failed chunk: altered or truncated.
		return copyCancellable(op, out, r, ErrDecrypt, ErrOutput)
	})
}

// writeAtomically runs fill against a 0600 temporary file in outPath's
// directory and renames it to outPath only when fill and the flush succeed.
func writeAtomically(outPath string, fill func(io.Writer) error) error {
	return writeVia(filepath.Dir(outPath), outPath, fill)
}

// writeVia runs fill against a 0600 temporary file in dir and moves it to
// outPath only when fill and the flush succeed. When dir and outPath are on
// different filesystems, the finished file is copied to a temporary file
// beside outPath and renamed from there, so outPath still appears whole.
func writeVia(dir, outPath string, fill func(io.Writer) error) (err error) {
	tmp, err := os.CreateTemp(dir, ".erebruspq-*.part")
	if err != nil {
		return ErrOutput
	}
	tmpName := tmp.Name()
	defer func() {
		if err != nil {
			tmp.Close()
			os.Remove(tmpName)
		}
	}()
	if err := tmp.Chmod(0o600); err != nil {
		return ErrOutput
	}
	if err := fill(tmp); err != nil {
		return err
	}
	if err := tmp.Sync(); err != nil {
		return ErrOutput
	}
	if err := tmp.Close(); err != nil {
		return ErrOutput
	}
	if renErr := os.Rename(tmpName, outPath); renErr == nil {
		return nil
	} else if !isCrossDevice(renErr) {
		return ErrOutput
	}
	// Another filesystem. The content is complete (and, for a decrypt,
	// authenticated), so copying it across is safe. The copy lands in
	// outPath's own directory, where the rename can succeed; only a
	// cross-device error takes this path, so it does not call back here.
	src, err := os.Open(tmpName)
	if err != nil {
		return ErrOutput
	}
	defer src.Close()
	if err := writeAtomically(outPath, func(out io.Writer) error {
		if _, err := io.Copy(out, src); err != nil {
			return ErrOutput
		}
		return nil
	}); err != nil {
		return err
	}
	os.Remove(tmpName)
	return nil
}

// isCrossDevice reports a rename that failed because the two paths are on
// different filesystems. Windows uses ERROR_NOT_SAME_DEVICE (17), which is
// EEXIST on Unix, so that number is only treated as a volume change there.
func isCrossDevice(err error) bool {
	if errors.Is(err, syscall.EXDEV) {
		return true
	}
	return runtime.GOOS == "windows" && errors.Is(err, syscall.Errno(17))
}

// copyCancellable streams src to dst, checking op before every chunk. Read
// and write failures map to the given fixed errors.
func copyCancellable(op *Operation, dst io.Writer, src io.Reader, readErr, writeErr error) error {
	buf := make([]byte, copyBuffer)
	for {
		if op.Cancelled() {
			return ErrCancelled
		}
		n, rerr := src.Read(buf)
		if n > 0 {
			if _, werr := dst.Write(buf[:n]); werr != nil {
				return writeErr
			}
		}
		if rerr == io.EOF {
			return nil
		}
		if rerr != nil {
			return readErr
		}
	}
}
