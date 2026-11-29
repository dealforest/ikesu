package client

import (
	"github.com/kazuph/ikesu/internal/render"
	"github.com/kazuph/ikesu/internal/tui"
	"time"
)

func (m *machineClient) paintKoi(now time.Time) error {
	if m.koiRetained {
		m.koiNext = time.Time{}
		return nil
	}
	if !m.koiInput.KoiKitty {
		m.koiNext = time.Time{}
		return m.paint()
	}
	if m.outputFence.Waiting(now) {
		m.paintQueued = true
		return nil
	}
	in := m.koiInput
	if m.mouse.cellW > 0 && m.mouse.cellH > 0 {
		in.KoiCellW, in.KoiCellH = m.mouse.cellW, m.mouse.cellH
	}
	m.koiClock.Apply(&in, &m.sidebar, now, tui.FossilExpiry())
	frame := render.AnimateKoi(m.koiScene, in)
	m.koiClock.AcceptFrame(frame.KoiScene)
	m.koiInput = in
	data := m.frames.KoiFrame(frame, m.regions.AnchorX, m.regions.AnchorY, m.regions.AnchorVisible)
	m.koiVisible = !m.blurred && frame.KoiActive
	m.koiNext = time.Time{}
	if m.koiVisible {
		m.koiNext = now.Add(frame.KoiScene.UpdateInterval())
	}
	if len(data) == 0 {
		return nil
	}
	if m.frames.RequiresImageFence() && m.outputFence.Written(data, now) {
		data = append(data, render.TerminalStatusQuery...)
	}
	_, err := m.out.Write(data)
	return err
}
