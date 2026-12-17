package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"
)

// The node-made vector shared with erebruspq's TestSharedSignatureVector.
const (
	vectorNodeID    = "12D3KooWJ1TsijH7H5F74hfAD5XishQz3sxrmAtVY37GtNd9CqYf"
	vectorWGPub     = "wOLuwnTGzkkCC1WiV2t5HpJ56FftZyXTK0WnWxSDFkI="
	vectorRecipient = "age1pq13ya5dqjj0zm4e34lxjdj9gvxv95uwgw598yd0yy23z6jfuyft6r36a0v267ukrgawvy89qmecj53cat4fj7z38r7jp4mh9flyt384z8xwlu65jkd5zhy9wyj4a95x4x88q4ahqq4v0phdj6xf26zld5zhs6f2frh9d9hwe276h7fu8k5psa8p0795s5lf6t279tn8y4sw05rxj23v88xp92dgaa45jsxpt0e9zgkhfwxzjs4nw99v9nskjktwfv0ceyekcazut4edj0vra35psracq200zp6zef5hg45v5xjcpcgagx047yx5w5vxx9qgj9cgfgruawz5xdd83r87j2mt8r5n0js57zwsawvj95tpezxeqhv2mq67356m6t53aduk0yywlqwysh93vuxwaaze4w2qx5xjvyyqhzymq7r3z4tneckkw34vdh2kc8dwpc0r7x8lxj4z4l286pl3djn4zw6nz9z26p4x8p5jlcgq3rgnrql3yemhw22l05td42c5q0q99f2ccrzw89uf7knp3uasljlfpu5npshx4e8jj6hzu7wgeqtzxn7kzugnmj6mv3sfq4wn2f6x78d95pnx3u3jyf4qfh240kyxc40ffz5np5eavtfskhfv9w55jzr9u9c09mrqvcjku84vuvvcjcedeq0wsyrv9khkxhaddvrgusdyw4x3c992pxgqwdzsadegsxjs4rh6y6s26jvnu68qauf9saevzgs3jug5nhty4y428zh03yea34yemjfkl6kp9w3y7hv9qgxz9eycg3xz99tkju03q3emy5ujzw8pdz8g3p30h02vfpx0zt6ug345efj4rh68n49nqrt0fkpljnvrguppegs9k9gyp8j3pqshpd8pyt65thyjsa4y6pxmx7ly77g255n630938rcyqrfq6pjd4q50f24rrnsfyfxqfq7mswdkptm482n9h8swersxk7c9w5wn423njmsmf6s490hga85uddkg2arnut4qe7hgsfu09kqxxzkzfdhq3a63e0kyx9y0v0eylxt55ywnp7tcq4v250752h2hpc8x2kwhjpq0mp9dt0wvezlkk2f89gf86ryuufj3uppvz28rg05wzsr844q4s3ynfr40ve8s948md6v5e4tzk0fxjapfj6vjn9ss2dux32z07fqjggx5dh35a6y3dgrgvcqs4xeyde8p24w5tyk4x6ra3zq2nsvnugxr3vtut9vad2tpq4yjwg3pw9ahjf3mpcsu4jsnp5yfmvmzsh0ypws9pcgfzrna64q2ccekdphcuc4xvpxntyjqees9jn2weemt3vlwd7fxaqxa3sq7almdd9gcjukgseq4quey5gkan2uh8fepvwpz489865yl8d23k43kj3l3dc2uazplyd83saetjl2e86kfxguvgcshwsjgzgj3yju9953krzkwa7lkeuxw6a5p42n2esrg8cyape26j5jetss0sxc0cxcfpqvnf9dzfg0jpkpwtre2qejsqurwqyenqgkdnuuwu4twvpnjndhtdfwmurgyavryfvuznqzgast2sp53asg63zr4cl9yyl3xqvecfx4sly6e3y3lv9sk5tj5up8c2xe6j4zlaask7c58ufpwg2puqtutuqae2tqf0z5hau28zckqjveuwslfh33ppjp2sftkk4wt2j42uz5azqnr0g8q84ywrqy6j8tc3jawq3j904utlrhxhegz6te3deq5g2vlzvvew63zpyudsh2gqc9xed55982gjsejruy4y9vugnx05m86d3459rzgzdrspez6ugryt6z0rr93tq4g4hevkty8g5ahq73dklggevuf8jy7nsc5c42fc4yqqd87tm8qaww2mu6d3w8dj2g6dpy73kezqzgrwflzzw84xz5nad5vdquka4z43w4zlff0ydynzlz"
	vectorSig       = "Nci8X9UsTJotDAN16dQB43lA8mdLlzmpI2FrsH+xNMdNJIYirGXv+M3HhHRi3LBddJI1LvrhEjJUtA2NjYQGCA=="
)

func call(t *testing.T, in string) (response, int) {
	t.Helper()
	var out bytes.Buffer
	code := run(strings.NewReader(in), &out)
	var res response
	if err := json.Unmarshal(out.Bytes(), &res); err != nil {
		t.Fatalf("stdout is not one JSON object: %q", out.String())
	}
	return res, code
}

func requestJSON(t *testing.T, sig string) string {
	t.Helper()
	b, err := json.Marshal(map[string]string{
		"nodeId":            vectorNodeID,
		"nodeWgPublicKey":   vectorWGPub,
		"clientWgPublicKey": base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{7}, 32)),
		"pskRecipient":      vectorRecipient,
		"pskRecipientSig":   sig,
	})
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func TestSealsForASignedRecipient(t *testing.T) {
	res, code := call(t, requestJSON(t, vectorSig))
	if code != 0 || res.Error != "" {
		t.Fatalf("exit %d, error %q", code, res.Error)
	}
	psk, err := base64.StdEncoding.Strict().DecodeString(res.PSK)
	if err != nil || len(psk) != 32 {
		t.Fatal("psk is not 32 bytes of standard base64")
	}
	if res.Sealed == "" || strings.Contains(res.Sealed, res.PSK) {
		t.Fatal("sealed value is empty or carries the PSK in clear")
	}
}

func TestFailsClosed(t *testing.T) {
	bad := []byte(vectorSig)
	bad[3] ^= 0x01
	for name, in := range map[string]string{
		"bad signature": requestJSON(t, string(bad)),
		"not JSON":      "nodeId=x",
		"unknown field": `{"nodeId":"x","psk":"chosen"}`,
		"empty":         "",
	} {
		res, code := call(t, in)
		if code != 1 || res.Error == "" || res.PSK != "" || res.Sealed != "" {
			t.Errorf("%s: exit %d, %+v", name, code, res)
		}
	}
}
