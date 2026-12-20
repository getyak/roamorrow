package harness

import (
	"bytes"
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"slices"
	"strings"

	"github.com/gin-gonic/gin"
)

const doubaoFlashURL = "https://openspeech.bytedance.com/api/v3/auc/bigmodel/recognize/flash"

// Flash auto mode covers Chinese dialects and English. Additional languages
// must be requested explicitly in audio.language.
var doubaoLanguages = strings.Fields("zh-CN en-US yue-CN ja-JP ko-KR id-ID es-MX pt-BR de-DE fr-FR fil-PH ms-MY th-TH ar-SA it-IT bn-BD el-GR nl-NL ru-RU tr-TR vi-VN pl-PL ro-RO ne-NP uk-UA")

// This is a user action, never an agent tool. No provider receives the user's
// account ID, conversation, original filename or the container's metadata.
func (s *Server) voiceEnabled(id string) bool {
	return s.cfg.FirstPartyAuth && footprintUUID.MatchString(id) && id == s.cfg.DoubaoAccount &&
		s.cfg.DoubaoAppID != "" && s.cfg.DoubaoAccessToken != ""
}

func (s *Server) handleVoiceAvailability(c *gin.Context) {
	c.Header("Cache-Control", "no-store")
	ident, _ := IdentityFrom(c)
	c.JSON(200, gin.H{"doubao": s.voiceEnabled(ident.ID), "languages": doubaoLanguages})
}

// Accept only the canonical 16kHz, mono signed 16-bit PCM container created
// by the client. Match CompanionMediaAttachment's 180s import envelope.
const maxVoiceBytes = 44 + 180*16000*2

func validVoiceWAV(b []byte) bool {
	return len(b) > 44 && len(b) <= maxVoiceBytes && len(b)%2 == 0 &&
		string(b[:4]) == "RIFF" && int(binary.LittleEndian.Uint32(b[4:8])) == len(b)-8 &&
		string(b[8:40]) == "WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x80\x3e\x00\x00\x00\x7d\x00\x00\x02\x00\x10\x00data" &&
		int(binary.LittleEndian.Uint32(b[40:44])) == len(b)-44
}

// The phone re-encodes the audio track into a fresh M4A, without copying the
// original container. Check the outer boxes before relaying those bytes.
func validVoiceM4A(b []byte) bool {
	if len(b) < 16 || string(b[4:12]) != "ftypM4A " {
		return false
	}
	var meta, media bool
	for len(b) > 0 {
		if len(b) < 8 {
			return false
		}
		n := int(binary.BigEndian.Uint32(b[:4]))
		if n < 8 || n > len(b) {
			return false
		}
		switch string(b[4:8]) {
		case "ftyp":
			if n < 16 {
				return false
			}
		case "moov":
			meta = n > 8
		case "mdat":
			media = n > 8
		case "free", "wide", "skip":
		default:
			return false
		}
		b = b[n:]
	}
	return meta && media
}

func (s *Server) handleTranscribe(c *gin.Context) {
	c.Header("Cache-Control", "no-store")
	ident, _ := IdentityFrom(c)
	if !s.voiceEnabled(ident.ID) {
		failJSON(c, 403, "voice unavailable")
		return
	}
	var format string
	var valid func([]byte) bool
	switch c.ContentType() {
	case "audio/mp4":
		format, valid = "m4a", validVoiceM4A
	case "audio/wav":
		format, valid = "wav", validVoiceWAV
	default:
		failJSON(c, 415, "expected audio/mp4 or audio/wav")
		return
	}
	language := c.GetHeader("X-Voice-Language")
	if language != "" && !slices.Contains(doubaoLanguages, language) {
		failJSON(c, 400, "unsupported language")
		return
	}
	audio, err := io.ReadAll(http.MaxBytesReader(c.Writer, c.Request.Body, maxVoiceBytes))
	if err != nil || !valid(audio) {
		failJSON(c, 400, "invalid audio")
		return
	}
	id := make([]byte, 16)
	rand.Read(id)
	id[6] = id[6]&15 | 64
	id[8] = id[8]&63 | 128
	rid := fmt.Sprintf("%x-%x-%x-%x-%x", id[:4], id[4:6], id[6:8], id[8:10], id[10:])
	input := gin.H{"data": audio, "format": format}
	if language != "" {
		input["language"] = language
	}
	body, err := json.Marshal(gin.H{
		"user":    gin.H{"uid": rid},
		"audio":   input,
		"request": gin.H{"model_name": "bigmodel", "enable_ddc": false},
	})
	if err != nil {
		failJSON(c, 500, "voice unavailable")
		return
	}
	req, err := http.NewRequestWithContext(c.Request.Context(), http.MethodPost, doubaoFlashURL, bytes.NewReader(body))
	if err != nil {
		failJSON(c, 500, "voice unavailable")
		return
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Api-App-Key", s.cfg.DoubaoAppID)
	req.Header.Set("X-Api-Access-Key", s.cfg.DoubaoAccessToken)
	req.Header.Set("X-Api-Resource-Id", "volc.bigasr.auc_turbo")
	req.Header.Set("X-Api-Request-Id", rid)
	req.Header.Set("X-Api-Sequence", "-1")
	res, err := s.voiceClient.Do(req)
	if err != nil {
		failJSON(c, 502, "voice service unavailable")
		return
	}
	defer res.Body.Close()
	status := res.Header.Get("X-Api-Status-Code")
	if status == "20000003" || status == "45000002" {
		failJSON(c, 422, "no speech")
		return
	}
	if res.StatusCode != 200 || status != "20000000" {
		failJSON(c, 502, "voice service unavailable")
		return
	}
	var out struct {
		Result struct {
			Text string `json:"text"`
		} `json:"result"`
	}
	raw, err := io.ReadAll(io.LimitReader(res.Body, 1<<20))
	if err != nil || json.Unmarshal(raw, &out) != nil {
		failJSON(c, 502, "voice service unavailable")
		return
	}
	text := strings.TrimSpace(out.Result.Text)
	if text == "" {
		failJSON(c, 422, "no speech")
		return
	}
	c.JSON(200, gin.H{"text": text, "provider": "doubao"})
}
