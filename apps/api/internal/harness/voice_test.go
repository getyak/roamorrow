package harness

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestVoiceScopeAndPrivacy(t *testing.T) {
	h := newTestHarness(t)
	const owner = "11a00000-0000-4000-8000-000000000001"
	h.auth("mine", owner, "fixture@example.org")
	h.auth("other", "11a00000-0000-4000-8000-000000000002", "other@example.org")
	h.srv.cfg.FirstPartyAuth = true
	h.srv.cfg.DoubaoAppID = "app-fixture"
	h.srv.cfg.DoubaoAccessToken = "access-fixture"
	audio := []byte("RIFF....WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x80\x3e\x00\x00\x00\x7d\x00\x00\x02\x00\x10\x00data....\x00\x01")
	binary.LittleEndian.PutUint32(audio[4:], 38)
	binary.LittleEndian.PutUint32(audio[40:], 2)
	count := 0
	status := "20000000"
	h.srv.voiceClient.Transport = travelRoundTrip(func(r *http.Request) (*http.Response, error) {
		count++
		data, err := io.ReadAll(r.Body)
		if err != nil || r.URL.String() != doubaoFlashURL || r.Header.Get("Authorization") != "" || r.Header.Get("X-Api-Access-Key") != "access-fixture" || r.Header.Get("X-Api-Resource-Id") != "volc.bigasr.auc_turbo" || bytes.Contains(data, []byte(owner)) || bytes.Contains(data, []byte("example.org")) {
			t.Fatal("invalid provider boundary")
		}
		var in struct {
			Audio struct {
				Data     []byte
				Language string
			}
		}
		if json.Unmarshal(data, &in) != nil || !bytes.Equal(in.Audio.Data, audio) || in.Audio.Language != "ja-JP" {
			t.Fatal("wrong payload")
		}
		res := &http.Response{StatusCode: 200, Header: http.Header{}, Body: io.NopCloser(strings.NewReader(`{"result":{"text":" 行程测试 "},"message":"secret-upstream"}`))}
		res.Header.Set("X-Api-Status-Code", status)
		return res, nil
	})
	request := func(token, language string, body []byte, want int) {
		t.Helper()
		r := httptest.NewRequest("POST", "/v1/harness/voice/transcribe", bytes.NewReader(body))
		r.Header.Set("Content-Type", "audio/wav")
		r.Header.Set("X-Voice-Language", language)
		if token != "" {
			r.Header.Set("Authorization", "Bearer "+token)
		}
		w := httptest.NewRecorder()
		h.engine.ServeHTTP(w, r)
		if w.Code != want || strings.Contains(w.Body.String(), "secret-upstream") {
			t.Fatalf("got %d, expected %d", w.Code, want)
		}
		if want == 200 && (!strings.Contains(w.Body.String(), "行程测试") || w.Header().Get("Cache-Control") != "no-store") {
			t.Fatal("bad response")
		}
	}
	request("mine", "ja-JP", audio, 403)
	h.srv.cfg.DoubaoAccount = owner
	request("", "ja-JP", audio, 401)
	request("other", "ja-JP", audio, 403)
	request("mine", "bogus", audio, 400)
	request("mine", "ja-JP", audio[:44], 400)
	request("mine", "ja-JP", append(bytes.Clone(audio), 1, 2), 400)
	if count != 0 {
		t.Fatal("forwarded invalid request")
	}
	request("mine", "ja-JP", audio, 200)
	status = "20000003"
	request("mine", "ja-JP", audio, 422)
	status = ""
	request("mine", "ja-JP", audio, 502)
	for _, secret := range []string{"行程测试", "access-fixture", "secret-upstream", owner} {
		if strings.Contains(h.logs.String(), secret) {
			t.Fatal("private data leaked into log")
		}
	}
}

func TestVoiceM4ABoxes(t *testing.T) {
	box := func(tag, payload string) []byte {
		b := append(make([]byte, 4), []byte(tag+payload)...)
		binary.BigEndian.PutUint32(b, uint32(len(b)))
		return b
	}
	head := box("ftyp", "M4A     ")
	file := bytes.Join([][]byte{head, box("moov", "meta"), box("free", ""), box("mdat", "audio")}, nil)
	if !validVoiceM4A(file) {
		t.Fatal("valid M4A boxes rejected")
	}
	for i := 0; i < len(file); i++ {
		if validVoiceM4A(file[:i]) {
			t.Fatal("accepted truncated file")
		}
	}
	for _, bad := range [][]byte{append(bytes.Clone(file), 0), append(bytes.Clone(file), box("junk", "bad")...), make([]byte, 128)} {
		if validVoiceM4A(bad) {
			t.Fatal("invalid boxes accepted")
		}
	}
}
