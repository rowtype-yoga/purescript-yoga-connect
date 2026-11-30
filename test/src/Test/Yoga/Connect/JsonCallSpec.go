package ffi

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
)

// PostJsonImpl makes a Connect unary call with a JSON body, as curl -H 'Content-Type:
// application/json' would. protojson spaces its output at random, so the answer comes compacted.
func PostJsonImpl(url string, body string) string {
	response, err := http.Post(url, "application/json", strings.NewReader(body))
	if err != nil {
		return err.Error()
	}
	defer response.Body.Close()
	answer, err := io.ReadAll(response.Body)
	if err != nil {
		return err.Error()
	}
	if response.StatusCode != http.StatusOK {
		var failure struct{ Code, Message string }
		json.Unmarshal(answer, &failure)
		return fmt.Sprintf("%d %s: %s", response.StatusCode, failure.Code, failure.Message)
	}
	compact := new(bytes.Buffer)
	if err := json.Compact(compact, answer); err != nil {
		return err.Error()
	}
	return compact.String()
}
