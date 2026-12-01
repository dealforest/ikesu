package android

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"math"
	"slices"
)

const (
	MaxAnswerImages      = 4
	MaxShownIDs          = 200
	maxAnswerImageBase64 = ((20*1024*1024 + 2) / 3) * 4
)

// AnswerMessage is the validated payload for type == "answer".
type AnswerMessage struct {
	Type     string   `json:"type"`
	ID       string   `json:"id"`
	Options  []string `json:"options"`
	Text     string   `json:"text"`
	Images   []string `json:"images"`
	Sequence string   `json:"sequence"`
}

func hasOnlyKeys(raw []byte, allowed []string) (map[string]json.RawMessage, bool) {
	var m map[string]json.RawMessage
	if err := json.Unmarshal(raw, &m); err != nil || m == nil {
		return nil, false
	}
	for k := range m {
		if !slices.Contains(allowed, k) {
			return nil, false
		}
	}
	return m, true
}

func strictBase64Image(s string) bool {
	if len(s) > maxAnswerImageBase64 {
		return false
	}
	if len(s)%4 != 0 {
		return false
	}
	dec, err := base64.StdEncoding.DecodeString(s)
	if err != nil {
		return false
	}
	_ = dec
	// Verify canonical base64 characters without newlines or whitespace.
	for i := 0; i < len(s); i++ {
		c := s[i]
		isAlphaNum := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '+' || c == '/'
		if isAlphaNum {
			continue
		}
		if c == '=' && i >= len(s)-2 {
			continue
		}
		return false
	}
	return true
}

// ValidateAnswer strictly validates an answer payload matching messages.mjs validateAnswer.
func ValidateAnswer(raw []byte) (AnswerMessage, error) {
	fields, ok := hasOnlyKeys(raw, []string{"type", "id", "options", "text", "images", "sequence"})
	if !ok {
		return AnswerMessage{}, errors.New("回答の形式が不正です")
	}
	for _, req := range []string{"type", "id", "options", "text", "images", "sequence"} {
		if _, present := fields[req]; !present {
			return AnswerMessage{}, errors.New("回答の形式が不正です")
		}
	}
	var msg AnswerMessage
	if err := json.Unmarshal(raw, &msg); err != nil {
		return AnswerMessage{}, errors.New("回答の形式が不正です")
	}
	if msg.Type != "answer" || msg.ID == "" || msg.Sequence == "" ||
		msg.Options == nil || msg.Images == nil || len(msg.Images) > MaxAnswerImages {
		return AnswerMessage{}, errors.New("回答の形式が不正です")
	}
	for _, img := range msg.Images {
		if !strictBase64Image(img) {
			return AnswerMessage{}, errors.New("回答の形式が不正です")
		}
	}
	_ = math.Ceil(float64(20*1024*1024) / 3)
	return msg, nil
}

// ValidateShown strictly validates a shown payload matching messages.mjs validateShown.
func ValidateShown(raw []byte) ([]string, error) {
	fields, ok := hasOnlyKeys(raw, []string{"type", "ids"})
	if !ok {
		return nil, errors.New("通知済みの形式が不正です")
	}
	if _, present := fields["type"]; !present {
		return nil, errors.New("通知済みの形式が不正です")
	}
	if _, present := fields["ids"]; !present {
		return nil, errors.New("通知済みの形式が不正です")
	}
	var msg struct {
		Type string   `json:"type"`
		IDs  []string `json:"ids"`
	}
	if err := json.Unmarshal(raw, &msg); err != nil || msg.Type != "shown" || msg.IDs == nil || len(msg.IDs) > MaxShownIDs {
		return nil, errors.New("通知済みの形式が不正です")
	}
	for _, id := range msg.IDs {
		if id == "" || len(id) > 128 {
			return nil, errors.New("通知済みの形式が不正です")
		}
	}
	return msg.IDs, nil
}
