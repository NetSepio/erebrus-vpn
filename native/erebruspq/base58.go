package erebruspq

import "math/big"

// base58Alphabet is the Bitcoin alphabet libp2p peer IDs use.
const base58Alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"

// base58Decode decodes a Bitcoin-alphabet base58 string. Peer IDs are short,
// so a big.Int is fine and keeps the library free of extra dependencies.
func base58Decode(s string) ([]byte, bool) {
	if s == "" || len(s) > 128 {
		return nil, false
	}
	var index [256]int8
	for i := range index {
		index[i] = -1
	}
	for i := 0; i < len(base58Alphabet); i++ {
		index[base58Alphabet[i]] = int8(i)
	}
	n := new(big.Int)
	radix := big.NewInt(58)
	zeros := 0
	for zeros < len(s) && s[zeros] == '1' {
		zeros++
	}
	for i := 0; i < len(s); i++ {
		d := index[s[i]]
		if d < 0 {
			return nil, false
		}
		n.Mul(n, radix)
		n.Add(n, big.NewInt(int64(d)))
	}
	return append(make([]byte, zeros), n.Bytes()...), true
}
