package server

import (
	"github.com/kazuph/ikesu/internal/benchstage"
	"github.com/kazuph/ikesu/internal/endpoint"
)

func (s *Server) viewerInput(c *clientConn, m clientMsg) {
	defer benchstage.Span("server.input")()
	data, err := decode64(m.Data)
	if err != nil {
		data = nil
	}
	receipts := endpoint.Allows(c.available, endpoint.InputReceiptGeneration, s.endpointPeer.Methods, "input_receipt")
	// One app-loop step admits and applies the key, so a key from another
	// connection of the same client cannot slip in between.
	s.app.Do(func() {
		if !s.admitOrderedInput(c, m.InputSequence) {
			return
		}
		if m.EndPrefix && c.viewer != nil {
			c.viewer.EndPrefix(s.app)
		}
		if len(data) > 0 {
			s.mu.Lock()
			s.client = c
			s.lastUse++
			c.lastUse = s.lastUse
			s.mu.Unlock()
			if m.TargetPane != 0 {
				if !c.heldRefused && !c.viewer.InputToPane(s.app, data, m.TargetPane) {
					c.heldRefused = true
					c.post(clientMsg{Type: "error", Reason: endpoint.HeldInputLost})
				}
			} else if m.Type == "paste" {
				c.viewer.Paste(s.app, string(data))
			} else if m.ViewAction != "" {
				c.viewer.InputAction(s.app, data, m.SidebarJobs, m.ViewAction, m.ActionIndex)
			} else {
				c.viewer.InputWithSidebarPanel(s.app, data, m.SidebarJobs)
			}
		}
		if receipts {
			c.viewer.RecordInput(s.app, m.InputSequence)
		}
	})
}

// inputOrderLimit bounds remembered display clients; beyond it only clients
// with a live connection are kept.
const inputOrderLimit = 256

// admitOrderedInput runs on the app loop. A client with InputOrderMethod
// numbers its keys across reconnects; a key numbered at or below the last
// one processed for that client comes from a retired connection and is
// dropped, so its keys reach the panes at most once and in order
// (docs/formal/endpoint-supervisor, InputsInOrder).
func (s *Server) admitOrderedInput(c *clientConn, sequence uint64) bool {
	if c.inputClient == "" || sequence == 0 {
		return true
	}
	if last, ok := s.inputOrder[c.inputClient]; ok && sequence <= last {
		return false
	}
	if s.inputOrder == nil {
		s.inputOrder = map[string]uint64{}
	}
	if _, known := s.inputOrder[c.inputClient]; !known && len(s.inputOrder) >= inputOrderLimit {
		live := map[string]bool{}
		s.mu.Lock()
		for other := range s.clients {
			live[other.inputClient] = true
		}
		s.mu.Unlock()
		for client := range s.inputOrder {
			if !live[client] {
				delete(s.inputOrder, client)
			}
		}
	}
	s.inputOrder[c.inputClient] = sequence
	return true
}
