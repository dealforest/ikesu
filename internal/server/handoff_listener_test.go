package server

import (
	"context"
	"net"
	"strings"
	"testing"

	"github.com/kazuph/ikesu/internal/api"
)

func TestTransferHandoffRejectsNonUnixListenersBeforePausing(t *testing.T) {
	for _, tc := range []struct {
		name        string
		api, client net.Listener
	}{
		{name: "API", api: &net.TCPListener{}},
		{name: "client", api: &net.UnixListener{}, client: &net.TCPListener{}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := &Server{apiLn: tc.api, clientLn: tc.client}
			if err := s.transferHandoff(context.Background(), "", api.ServerLiveHandoffParams{}, startHandoffTimes(nil)); err == nil || !strings.Contains(err.Error(), tc.name+" listener") {
				t.Fatalf("unexpected transfer result: %v", err)
			}
		})
	}
}
