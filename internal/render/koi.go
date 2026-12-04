package render

import (
	"image/color"
	"math"
)

var waterBG = color.RGBA{0x0d, 0x2b, 0x3a, 0xff}

// KoiCount reserves four rotation boxes per fish (25% maximum coverage).
// The agreed rotation box is ten columns by five rows.
func KoiCount(agents, pondW, pondH int) int {
	if agents <= 0 || pondW < 12 || pondH < 3 {
		return 0
	}
	return min(agents, pondW*pondH/(10*5*4))
}

func koiHash(i int) float64 {
	x := math.Sin(float64(i)*12.9898+78.233) * 43758.5453
	return x - math.Floor(x)
}
