package server

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"net"

	"github.com/kazuph/ikesu/internal/api"
)

func (s *Server) serveGraphicsStream(ctx context.Context, conn net.Conn, reader *bufio.Reader, req *api.Request) {
	var target api.PaneGraphicsClearParams
	if err := req.DecodeParams(&target); err != nil {
		_ = api.WriteResponse(conn, api.Failure(req.ID, api.ErrInvalidRequest, err.Error()))
		return
	}
	var opened api.Response
	pid := -1
	if !s.app.DoContext(ctx, func() {
		opened = s.graphicsRequest(req)
		pid, _, _, _ = s.findPane(target.PaneID)
	}) {
		return
	}
	if err := api.WriteResponse(conn, opened); err != nil || opened.Err != nil {
		return
	}
	owner := s.graphicsStreamOwner.Add(1)
	layers := map[string]*string{}
	defer func() {
		s.enqueueAppCleanup(func() {
			delete(s.graphicsFiles.streams, owner)
			if pane := s.sup.Get(pid); pane != nil {
				for _, id := range layers {
					// The stream is gone; a layer that is already cleared is fine.
					_ = pane.ClearGraphicsLayer(id, owner)
				}
			}
		})
	}()
	fail := func(message string) {
		_ = api.WriteResponse(conn, api.Failure(req.ID, "invalid_frame", message))
	}
	frames := newGraphicsFrameReader(conn, reader)
	for {
		frame, err := frames.header()
		if err != nil {
			if err != io.EOF {
				fail(err.Error())
			}
			return
		}
		if frame.File != nil {
			if frame.LayerID == nil {
				frame.LayerID = target.LayerID
			}
			id := fmt.Sprintf("%s:file:%d", req.ID, frame.Sequence)
			key := "primary"
			if frame.LayerID != nil {
				key = *frame.LayerID
			}
			layers[key] = frame.LayerID
			if failure := s.serveGraphicsFile(ctx, conn, pid, frame, owner); failure != nil {
				_ = api.WriteResponse(conn, api.Failure(id, failure.Code, failure.Message))
				return
			}
			if !graphicsProducerConnected(conn) {
				return
			}
			if err := api.WriteResponse(conn, api.Success(id, struct {
				Type     string `json:"type"`
				Sequence uint64 `json:"sequence"`
				Revision uint64 `json:"revision"`
			}{"pane_graphics_frame_ack", frame.Sequence, frame.Revision})); err != nil {
				return
			}
			continue
		}
		if frame.DataLength == nil {
			fail("frame requires data_length or file")
			return
		}
		if *frame.DataLength > uint64(^uint(0)>>1) {
			fail("frame data length exceeds addressable memory")
			return
		}
		data, err := frames.body(*frame.DataLength)
		if err != nil || uint64(len(data)) != *frame.DataLength {
			fail("incomplete frame data")
			return
		}
		if frame.LayerID == nil {
			frame.LayerID = target.LayerID
		}
		var failure *api.Error
		if !s.app.DoContext(ctx, func() {
			pane := s.sup.Get(pid)
			if pane == nil {
				failure = &api.Error{Code: api.ErrPaneNotFound, Message: "stream pane no longer exists"}
				return
			}
			failure = s.sup.SetGraphicsLayer(pid, frame.PaneGraphicsSetParams, data, owner)
		}) {
			return
		}
		if failure != nil {
			_ = api.WriteResponse(conn, api.Failure(req.ID, failure.Code, failure.Message))
			return
		}
		key := "primary"
		if frame.LayerID != nil {
			key = *frame.LayerID
		}
		layers[key] = frame.LayerID
	}
}
