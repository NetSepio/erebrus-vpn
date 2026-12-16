// Command erebrus-seal runs erebruspq.SealPSK for the Windows and Linux apps,
// which run the sing-box CLI and link no Go library.
//
// It reads one JSON request on stdin and writes one JSON line on stdout:
//
//	in:  {"nodeId","nodeWgPublicKey","clientWgPublicKey","pskRecipient","pskRecipientSig"}
//	out: {"psk","sealed"}  or  {"error"} with exit status 1
//
// The request carries only public values. The PSK leaves through the pipe to
// the parent process once and is never logged or written anywhere else. Error
// texts are erebruspq's fixed messages and carry no key material.
package main

import (
	"encoding/json"
	"io"
	"os"

	"github.com/NetSepio/erebrus-vpn/native/erebruspq"
)

type request struct {
	NodeID            string `json:"nodeId"`
	NodeWGPublicKey   string `json:"nodeWgPublicKey"`
	ClientWGPublicKey string `json:"clientWgPublicKey"`
	PSKRecipient      string `json:"pskRecipient"`
	PSKRecipientSig   string `json:"pskRecipientSig"`
}

type response struct {
	PSK    string `json:"psk,omitempty"`
	Sealed string `json:"sealed,omitempty"`
	Error  string `json:"error,omitempty"`
}

// maxRequest bounds stdin: a request is a few kilobytes at most.
const maxRequest = 64 << 10

func main() {
	os.Exit(run(os.Stdin, os.Stdout))
}

func run(in io.Reader, out io.Writer) int {
	enc := json.NewEncoder(out)
	var req request
	dec := json.NewDecoder(io.LimitReader(in, maxRequest))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&req); err != nil {
		_ = enc.Encode(response{Error: "invalid request"})
		return 1
	}
	sealed, err := erebruspq.SealPSK(
		req.NodeID,
		req.NodeWGPublicKey,
		req.ClientWGPublicKey,
		req.PSKRecipient,
		req.PSKRecipientSig,
	)
	if err != nil {
		_ = enc.Encode(response{Error: err.Error()})
		return 1
	}
	if err := enc.Encode(response{PSK: sealed.PSK, Sealed: sealed.Sealed}); err != nil {
		return 1
	}
	return 0
}
