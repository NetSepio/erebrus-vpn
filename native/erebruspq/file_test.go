package erebruspq

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"filippo.io/age"
)

func writeFile(t *testing.T, dir, name string, data []byte) string {
	t.Helper()
	p := filepath.Join(dir, name)
	if err := os.WriteFile(p, data, 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

// assertNoOutput checks that a failed operation left neither the output nor
// any temporary file behind.
func assertNoOutput(t *testing.T, dir, out string) {
	t.Helper()
	if _, err := os.Stat(out); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("output %s exists after a failure", filepath.Base(out))
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range entries {
		if strings.HasPrefix(e.Name(), ".erebruspq-") {
			t.Fatalf("partial file %s was left behind", e.Name())
		}
	}
}

func newIdentity(t *testing.T) *Identity {
	t.Helper()
	id, err := GenerateIdentity()
	if err != nil {
		t.Fatal(err)
	}
	return id
}

func TestGenerateIdentity(t *testing.T) {
	id := newIdentity(t)
	if !strings.HasPrefix(id.Secret, "AGE-SECRET-KEY-PQ-1") || !strings.HasPrefix(id.Recipient, "age1pq1") {
		t.Fatal("identity is not an age hybrid key pair")
	}
	r, err := RecipientOf(id.Secret)
	if err != nil || r != id.Recipient {
		t.Fatalf("RecipientOf = %v; want the generated recipient", err)
	}
	if other := newIdentity(t); other.Secret == id.Secret {
		t.Fatal("two identities are equal")
	}
}

func TestEncryptDecryptRoundTrip(t *testing.T) {
	dir := t.TempDir()
	a, b, outsider := newIdentity(t), newIdentity(t), newIdentity(t)
	plain := make([]byte, 300_000) // several 64 KiB chunks
	if _, err := rand.Read(plain); err != nil {
		t.Fatal(err)
	}
	in := writeFile(t, dir, "in.bin", plain)
	sealed := filepath.Join(dir, "in.bin.age")
	if err := EncryptFile(NewOperation(), in, sealed, a.Recipient+"\n"+b.Recipient+"\n"); err != nil {
		t.Fatalf("EncryptFile: %v", err)
	}
	if ok, err := IsSealed(sealed); err != nil || !ok {
		t.Fatal("output does not start with the age header")
	}
	if ok, _ := IsSealed(in); ok {
		t.Fatal("plaintext reported as sealed")
	}
	ct, _ := os.ReadFile(sealed)
	if bytes.Contains(ct, plain[:64]) {
		t.Fatal("ciphertext contains plaintext")
	}

	for name, id := range map[string]*Identity{"a": a, "b": b} {
		out := filepath.Join(dir, "out-"+name)
		if err := DecryptFile(NewOperation(), sealed, out, t.TempDir(), id.Secret); err != nil {
			t.Fatalf("recipient %s cannot decrypt: %v", name, err)
		}
		got, _ := os.ReadFile(out)
		if !bytes.Equal(got, plain) {
			t.Fatalf("recipient %s got different plaintext", name)
		}
		if fi, _ := os.Stat(out); fi.Mode().Perm() != 0o600 {
			t.Fatalf("plaintext mode = %v, want 0600", fi.Mode().Perm())
		}
	}

	out := filepath.Join(dir, "out-outsider")
	if err := DecryptFile(NewOperation(), sealed, out, t.TempDir(), outsider.Secret); !errors.Is(err, ErrDecrypt) {
		t.Fatalf("an unpaired identity: err = %v, want ErrDecrypt", err)
	}
	assertNoOutput(t, dir, out)
}

// Only hybrid recipients are accepted, and age itself refuses to mix hybrid
// and classical recipients in one file. Both guards are pinned here.
func TestHybridRecipientsOnly(t *testing.T) {
	dir := t.TempDir()
	in := writeFile(t, dir, "in", []byte("x"))
	hybrid := newIdentity(t)
	x25519, err := age.GenerateX25519Identity()
	if err != nil {
		t.Fatal(err)
	}
	for name, rcpts := range map[string]string{
		"classical only":       x25519.Recipient().String(),
		"hybrid and classical": hybrid.Recipient + "\n" + x25519.Recipient().String(),
		"garbage":              "age1pq1notakey",
		"ssh key":              "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGq",
		"none":                 "\n \n",
	} {
		t.Run(name, func(t *testing.T) {
			out := filepath.Join(dir, "out")
			err := EncryptFile(nil, in, out, rcpts)
			if !errors.Is(err, ErrRecipient) && !errors.Is(err, ErrNoRecipients) {
				t.Fatalf("err = %v, want a recipient error", err)
			}
			assertNoOutput(t, dir, out)
		})
	}

	hr, err := age.ParseHybridRecipient(hybrid.Recipient)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := age.Encrypt(io.Discard, hr, x25519.Recipient()); err == nil {
		t.Fatal("age accepted a hybrid recipient mixed with a classical one")
	}
}

func TestTamperedFilesLeaveNoOutput(t *testing.T) {
	dir := t.TempDir()
	id := newIdentity(t)
	plain := bytes.Repeat([]byte("erebrus drop "), 20_000) // ~260 KB, 4+ chunks
	in := writeFile(t, dir, "in", plain)
	sealed := filepath.Join(dir, "sealed.age")
	if err := EncryptFile(nil, in, sealed, id.Recipient); err != nil {
		t.Fatal(err)
	}
	good, _ := os.ReadFile(sealed)

	mutate := map[string]func([]byte) []byte{
		"truncated mid-stream":  func(b []byte) []byte { return b[:len(b)/2] },
		"final chunk dropped":   func(b []byte) []byte { return b[:len(b)-(len(b)-1700)%65552-1] },
		"last byte removed":     func(b []byte) []byte { return b[:len(b)-1] },
		"bit flipped in body":   func(b []byte) []byte { c := bytes.Clone(b); c[len(c)-100] ^= 0x01; return c },
		"bit flipped in header": func(b []byte) []byte { c := bytes.Clone(b); c[60] ^= 0x01; return c },
		"bytes appended":        func(b []byte) []byte { return append(bytes.Clone(b), 0) },
		"not an age file":       func([]byte) []byte { return []byte("plain text, not sealed") },
		"empty":                 func([]byte) []byte { return nil },
	}
	for name, m := range mutate {
		t.Run(name, func(t *testing.T) {
			bad := writeFile(t, dir, "bad.age", m(good))
			out := filepath.Join(dir, "plain-out")
			if err := DecryptFile(NewOperation(), bad, out, t.TempDir(), id.Secret); !errors.Is(err, ErrDecrypt) {
				t.Fatalf("err = %v, want ErrDecrypt", err)
			}
			assertNoOutput(t, dir, out)
		})
	}
}

func TestCancelDeletesPartialOutput(t *testing.T) {
	dir := t.TempDir()
	id := newIdentity(t)
	in := writeFile(t, dir, "in", make([]byte, 1<<20))

	op := NewOperation()
	op.Cancel()
	out := filepath.Join(dir, "sealed")
	if err := EncryptFile(op, in, out, id.Recipient); !errors.Is(err, ErrCancelled) {
		t.Fatalf("pre-cancelled encrypt: err = %v", err)
	}
	assertNoOutput(t, dir, out)

	if err := EncryptFile(nil, in, out, id.Recipient); err != nil {
		t.Fatal(err)
	}
	plainOut := filepath.Join(dir, "plain")
	op = NewOperation()
	op.Cancel()
	if err := DecryptFile(op, out, plainOut, t.TempDir(), id.Secret); !errors.Is(err, ErrCancelled) {
		t.Fatalf("pre-cancelled decrypt: err = %v", err)
	}
	assertNoOutput(t, dir, plainOut)
}

// cancelAfter is a reader that cancels op after n bytes, standing in for a
// user pressing cancel mid-transfer.
type cancelAfter struct {
	r    io.Reader
	n    int64
	op   *Operation
	read atomic.Int64
}

func (c *cancelAfter) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	if c.read.Add(int64(n)) >= c.n {
		c.op.Cancel()
	}
	return n, err
}

func TestCancelMidStream(t *testing.T) {
	dir := t.TempDir()
	op := NewOperation()
	src := &cancelAfter{r: io.LimitReader(zeroReader{}, 8<<20), n: 1 << 20, op: op}
	var sink bytes.Buffer
	if err := copyCancellable(op, &sink, src, ErrInput, ErrOutput); !errors.Is(err, ErrCancelled) {
		t.Fatalf("err = %v, want ErrCancelled", err)
	}
	if sink.Len() >= 8<<20 {
		t.Fatal("cancel did not stop the copy")
	}
	// The atomic writer removes its temp file on that error.
	out := filepath.Join(dir, "out")
	err := writeAtomically(out, func(w io.Writer) error {
		_, _ = w.Write([]byte("partial"))
		return ErrCancelled
	})
	if !errors.Is(err, ErrCancelled) {
		t.Fatal(err)
	}
	assertNoOutput(t, dir, out)
}

type zeroReader struct{}

func (zeroReader) Read(p []byte) (int, error) { clear(p); return len(p), nil }

func TestFingerprint(t *testing.T) {
	a, b := newIdentity(t), newIdentity(t)
	fa, err := Fingerprint(a.Recipient)
	if err != nil {
		t.Fatal(err)
	}
	if !regexp.MustCompile(`^\d{5}( \d{5}){5}$`).MatchString(fa) {
		t.Fatalf("fingerprint %q is not six groups of five digits", fa)
	}
	if again, _ := Fingerprint("  " + strings.ToUpper(a.Recipient) + "\n"); again != fa {
		t.Fatal("fingerprint depends on case or whitespace")
	}
	if fb, _ := Fingerprint(b.Recipient); fb == fa {
		t.Fatal("two recipients share a fingerprint")
	}
	if _, err := Fingerprint("age1notahybridkey"); !errors.Is(err, ErrRecipient) {
		t.Fatalf("err = %v, want ErrRecipient", err)
	}
}

type vectorFile struct {
	Vectors []struct {
		Ciphertext      string   `json:"ciphertext"`
		Identities      []string `json:"identities"`
		PlaintextSHA256 string   `json:"plaintext_sha256"`
		PlaintextLen    int      `json:"plaintext_len"`
	} `json:"vectors"`
}

// secretFrom reads the key line of an age identity file.
func secretFrom(t *testing.T, path string) string {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	for _, line := range strings.Split(string(b), "\n") {
		if strings.HasPrefix(line, "AGE-SECRET-KEY-PQ-1") {
			return line
		}
	}
	t.Fatalf("%s holds no hybrid identity", path)
	return ""
}

// Vectors made by the upstream age v1.3.2 CLI decrypt here, which is the code
// every platform runs. The fingerprints are pinned so a change to the format
// people compare is caught.
func TestUpstreamVectors(t *testing.T) {
	const vdir = "testdata/vectors"
	raw, err := os.ReadFile(filepath.Join(vdir, "vectors.json"))
	if err != nil {
		t.Fatal(err)
	}
	var vf vectorFile
	if err := json.Unmarshal(raw, &vf); err != nil {
		t.Fatal(err)
	}
	if len(vf.Vectors) == 0 {
		t.Fatal("no vectors")
	}
	secrets := map[string]string{}
	for _, name := range []string{"a", "b"} {
		secrets[name] = secretFrom(t, filepath.Join(vdir, "identity_"+name+".txt"))
		want, _ := os.ReadFile(filepath.Join(vdir, "recipient_"+name+".txt"))
		got, err := RecipientOf(secrets[name])
		if err != nil || got != strings.TrimSpace(string(want)) {
			t.Fatalf("identity %s does not derive its recipient", name)
		}
	}
	wantFP := map[string]string{
		"a": "43148 20557 93325 27898 03807 61235",
		"b": "65935 88621 79361 85016 43825 51081",
	}
	for name := range secrets {
		r, _ := RecipientOf(secrets[name])
		fp, _ := Fingerprint(r)
		if fp != wantFP[name] {
			t.Errorf("fingerprint of vector recipient %s = %q, pinned %q", name, fp, wantFP[name])
		}
	}

	dir := t.TempDir()
	for _, v := range vf.Vectors {
		for _, who := range v.Identities {
			out := filepath.Join(dir, v.Ciphertext+"."+who)
			if err := DecryptFile(nil, filepath.Join(vdir, v.Ciphertext), out, t.TempDir(), secrets[who]); err != nil {
				t.Fatalf("%s with identity %s: %v", v.Ciphertext, who, err)
			}
			got, _ := os.ReadFile(out)
			sum := sha256.Sum256(got)
			if hex.EncodeToString(sum[:]) != v.PlaintextSHA256 || len(got) != v.PlaintextLen {
				t.Fatalf("%s with identity %s: wrong plaintext", v.Ciphertext, who)
			}
		}
	}
}

// Errors never carry a path, a file name or a key.
func TestErrorsCarryNoSecrets(t *testing.T) {
	dir := t.TempDir()
	id := newIdentity(t)
	secretName := filepath.Join(dir, "salary-2026.xlsx")
	errs := []error{
		DecryptFile(nil, secretName, filepath.Join(dir, "o"), t.TempDir(), id.Secret),
		DecryptFile(nil, secretName, filepath.Join(dir, "o"), t.TempDir(), id.Secret[:len(id.Secret)-4]+"qqqq"),
		EncryptFile(nil, secretName, filepath.Join(dir, "o"), id.Recipient),
		EncryptFile(nil, secretName, filepath.Join(dir, "missing-dir", "o"), id.Recipient),
	}
	for _, err := range errs {
		if err == nil {
			t.Fatal("expected an error")
		}
		msg := err.Error()
		if strings.Contains(msg, "salary") || strings.Contains(msg, dir) || strings.Contains(msg, "AGE-SECRET") ||
			strings.Contains(msg, id.Secret[20:40]) {
			t.Fatalf("error leaks detail: %q", msg)
		}
	}
}

// Memory stays flat while a large file streams through. The default size
// keeps the suite fast; set EREBRUSPQ_LARGE_BYTES (e.g. 5368709120) to run
// the release check on a 5 GB file.
func TestLargeFileStreamsWithFlatMemory(t *testing.T) {
	size := int64(128 << 20)
	if s := os.Getenv("EREBRUSPQ_LARGE_BYTES"); s != "" {
		n, err := strconv.ParseInt(s, 10, 64)
		if err != nil {
			t.Fatal(err)
		}
		size = n
	} else if testing.Short() {
		t.Skip("short mode")
	}
	dir := t.TempDir()
	id := newIdentity(t)
	in := filepath.Join(dir, "big")
	f, err := os.Create(in)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := io.CopyN(f, zeroReader{}, size); err != nil {
		t.Fatal(err)
	}
	f.Close()

	var peak atomic.Uint64
	stop := make(chan struct{})
	done := make(chan struct{})
	go func() {
		defer close(done)
		var ms runtime.MemStats
		for {
			select {
			case <-stop:
				return
			case <-time.After(20 * time.Millisecond):
				runtime.ReadMemStats(&ms)
				if ms.HeapInuse > peak.Load() {
					peak.Store(ms.HeapInuse)
				}
			}
		}
	}()
	runtime.GC()
	var base runtime.MemStats
	runtime.ReadMemStats(&base)

	sealed := filepath.Join(dir, "big.age")
	start := time.Now()
	if err := EncryptFile(nil, in, sealed, id.Recipient); err != nil {
		t.Fatal(err)
	}
	encDur := time.Since(start)
	start = time.Now()
	if err := DecryptFile(nil, sealed, filepath.Join(dir, "big.out"), t.TempDir(), id.Secret); err != nil {
		t.Fatal(err)
	}
	decDur := time.Since(start)
	close(stop)
	<-done

	fi, _ := os.Stat(filepath.Join(dir, "big.out"))
	if fi.Size() != size {
		t.Fatalf("round trip size %d, want %d", fi.Size(), size)
	}
	growth := int64(peak.Load()) - int64(base.HeapInuse)
	t.Logf("%d MiB: encrypt %v (%.0f MiB/s), decrypt %v (%.0f MiB/s), peak heap growth %d KiB",
		size>>20, encDur, float64(size>>20)/encDur.Seconds(), decDur, float64(size>>20)/decDur.Seconds(), growth>>10)
	if growth > 16<<20 {
		t.Fatalf("heap grew by %d MiB while streaming %d MiB: not flat", growth>>20, size>>20)
	}
}

// TestDecryptStagesPlaintextPrivately: the plaintext is staged in the private
// directory, not beside the destination, and nothing is left in either place
// when the file fails to authenticate.
func TestDecryptStagesPlaintextPrivately(t *testing.T) {
	dir, private := t.TempDir(), t.TempDir()
	id := newIdentity(t)
	plain := filepath.Join(dir, "plain")
	if err := os.WriteFile(plain, bytes.Repeat([]byte("x"), 200<<10), 0o600); err != nil {
		t.Fatal(err)
	}
	sealed := filepath.Join(dir, "sealed.age")
	if err := EncryptFile(nil, plain, sealed, id.Recipient); err != nil {
		t.Fatal(err)
	}

	out := filepath.Join(dir, "out")
	if err := DecryptFile(nil, sealed, out, "", id.Secret); !errors.Is(err, ErrOutput) {
		t.Fatalf("no private dir: %v, want ErrOutput", err)
	}
	if _, err := os.Stat(out); !os.IsNotExist(err) {
		t.Fatal("output written without a private dir")
	}

	if err := DecryptFile(nil, sealed, out, private, id.Secret); err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(out); len(got) != 200<<10 {
		t.Fatalf("decrypted %d bytes", len(got))
	}

	// Truncate the last chunk: authentication fails at the end of the stream.
	raw, _ := os.ReadFile(sealed)
	bad := filepath.Join(dir, "bad.age")
	if err := os.WriteFile(bad, raw[:len(raw)-10], 0o600); err != nil {
		t.Fatal(err)
	}
	if err := DecryptFile(nil, bad, filepath.Join(dir, "bad.out"), private, id.Secret); !errors.Is(err, ErrDecrypt) {
		t.Fatalf("truncated: %v, want ErrDecrypt", err)
	}
	for _, d := range []string{dir, private} {
		entries, _ := os.ReadDir(d)
		for _, e := range entries {
			if strings.HasPrefix(e.Name(), ".erebruspq-") || e.Name() == "bad.out" {
				t.Fatalf("%s left behind in %s", e.Name(), d)
			}
		}
	}
}
