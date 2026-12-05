package render

import (
	"encoding/json"
	"hash/fnv"
	"image"
	"image/color"
	_ "image/png"
	"math"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"

	_ "golang.org/x/image/webp"
)

const (
	KoiThemeKoi      = "koi"
	KoiThemeCat      = "cat"
	KoiThemeVehicles = "vehicles"
	KoiThemePets     = "pets"
	KoiThemeCodexPfx = "codex:"
)

// CodexPetInfo describes a Codex-compatible pet discovered under ~/.codex/pets.
type CodexPetInfo struct {
	ID              string `json:"id"`
	DisplayName     string `json:"displayName"`
	SpritesheetPath string `json:"spritesheetPath"`
	Dir             string `json:"-"`
}

// KoiThemeOption represents a selectable sidebar mascot/pet theme.
type KoiThemeOption struct {
	ID    string
	Label string
}

// NormalizeKoiTheme canonicalizes a configured theme name.
func NormalizeKoiTheme(raw string) string {
	t := strings.TrimSpace(raw)
	switch strings.ToLower(t) {
	case "", KoiThemeKoi:
		return KoiThemeKoi
	case KoiThemeCat:
		return KoiThemeCat
	case KoiThemeVehicles, "car", "cars", "emergency":
		return KoiThemeVehicles
	case KoiThemePets, "pet", "codex":
		return KoiThemePets
	}
	if strings.HasPrefix(t, KoiThemeCodexPfx) {
		id := strings.TrimSpace(strings.TrimPrefix(t, KoiThemeCodexPfx))
		if id != "" && !strings.ContainsAny(id, "/\\") && !strings.Contains(id, "..") {
			return KoiThemeCodexPfx + id
		}
	}
	return KoiThemeKoi
}

// DefaultCodexPetsDir resolves $CODEX_HOME/pets or ~/.codex/pets.
func DefaultCodexPetsDir() string {
	if codexHome := strings.TrimSpace(os.Getenv("CODEX_HOME")); codexHome != "" {
		return filepath.Join(codexHome, "pets")
	}
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		return filepath.Join(home, ".codex", "pets")
	}
	return ""
}

// DiscoverCodexPets scans a Codex pets directory for valid pet.json + spritesheet packages.
func DiscoverCodexPets(petsDir string) []CodexPetInfo {
	if petsDir == "" {
		petsDir = DefaultCodexPetsDir()
	}
	if petsDir == "" {
		return nil
	}
	entries, err := os.ReadDir(petsDir)
	if err != nil {
		return nil
	}
	var pets []CodexPetInfo
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		dir := filepath.Join(petsDir, entry.Name())
		data, err := os.ReadFile(filepath.Join(dir, "pet.json"))
		if err != nil {
			continue
		}
		var info CodexPetInfo
		if err := json.Unmarshal(data, &info); err != nil {
			continue
		}
		if info.ID == "" {
			info.ID = entry.Name()
		}
		if info.DisplayName == "" {
			info.DisplayName = info.ID
		}
		if info.SpritesheetPath == "" {
			info.SpritesheetPath = "spritesheet.webp"
		}
		sheetPath := filepath.Join(dir, filepath.Clean(info.SpritesheetPath))
		if !strings.HasPrefix(sheetPath, dir+string(filepath.Separator)) {
			continue
		}
		if st, err := os.Stat(sheetPath); err != nil || st.IsDir() {
			continue
		}
		info.Dir = dir
		pets = append(pets, info)
	}
	sort.Slice(pets, func(i, j int) bool { return pets[i].ID < pets[j].ID })
	return pets
}

// AvailableKoiThemes returns built-in themes plus a unified "pets" theme when
// at least one Codex pet exists in petsDir.
func AvailableKoiThemes(petsDir string) []KoiThemeOption {
	opts := []KoiThemeOption{
		{ID: KoiThemeKoi, Label: "koi"},
		{ID: KoiThemeCat, Label: "cat"},
		{ID: KoiThemeVehicles, Label: "vehicles"},
	}
	if len(DiscoverCodexPets(petsDir)) > 0 {
		opts = append(opts, KoiThemeOption{
			ID:    KoiThemePets,
			Label: "pets",
		})
	}
	return opts
}

// NextKoiTheme cycles to the next available sidebar pet theme.
func NextKoiTheme(current, petsDir string) string {
	opts := AvailableKoiThemes(petsDir)
	if len(opts) == 0 {
		return KoiThemeKoi
	}
	cur := NormalizeKoiTheme(current)
	for i, opt := range opts {
		if opt.ID == cur {
			return opts[(i+1)%len(opts)].ID
		}
	}
	return opts[0].ID
}

// KoiThemeLabel returns a compact display label for menus/settings.
func KoiThemeLabel(theme, petsDir string) string {
	cur := NormalizeKoiTheme(theme)
	for _, opt := range AvailableKoiThemes(petsDir) {
		if opt.ID == cur {
			return opt.Label
		}
	}
	return cur
}

func koiSpriteKittyID(theme string, variety, direction, wag int) uint32 {
	t := NormalizeKoiTheme(theme)
	if t == KoiThemeKoi {
		return uint32(1 + (variety*16+direction)*8 + wag)
	}
	h := fnv.New32a()
	_, _ = h.Write([]byte(t))
	base := (h.Sum32() & 0x00ffffff) << 8
	if base < 0x10000 {
		base += 0x10000
	}
	return base + uint32(((variety&0xf)*16+(direction&0xf))*8+(wag&7)) + 1
}

// SidebarPetSprite dispatches the sidebar mascot artwork for the chosen theme.
// For the default "koi" theme: wide 1-row bands (left sidebar) render the side-view koi,
// while taller pond boxes (right sidebar) retain the top-down pond koi.
func SidebarPetSprite(theme string, variety, direction, wag, w, h int, petsDir string) *image.RGBA {
	t := NormalizeKoiTheme(theme)
	facingLeft := 0
	if w < 2*h {
		// Convert 16-direction pond heading to left(1)/right(0) for side-view themes.
		if direction >= 4 && direction <= 12 {
			facingLeft = 1
		}
	} else if direction == 1 {
		facingLeft = 1
	}

	switch {
	case t == KoiThemeCat:
		return CatSprite(variety, facingLeft, wag, w, h)
	case t == KoiThemeVehicles:
		return VehicleSprite(variety, facingLeft, wag, w, h)
	case t == KoiThemePets:
		pets := DiscoverCodexPets(petsDir)
		if len(pets) > 0 {
			idx := variety % len(pets)
			if idx < 0 {
				idx += len(pets)
			}
			if img := CodexPetSprite(pets[idx].ID, facingLeft, wag, w, h, petsDir); img != nil {
				return img
			}
		}
		return KoiSideSprite(variety, facingLeft, wag, w, h)
	case strings.HasPrefix(t, KoiThemeCodexPfx):
		petID := strings.TrimPrefix(t, KoiThemeCodexPfx)
		if img := CodexPetSprite(petID, facingLeft, wag, w, h, petsDir); img != nil {
			return img
		}
		// Fallback gracefully to side-view koi if the pet folder was removed.
		return KoiSideSprite(variety, facingLeft, wag, w, h)
	default:
		if w < 2*h {
			return koiPondSprite(variety, direction, wag, w, h)
		}
		return KoiSideSprite(variety, facingLeft, wag, w, h)
	}
}

// KoiSideSprite renders a side-view (profile) Nishikigoi swimming horizontally.
func KoiSideSprite(variety, direction, wag, w, h int) *image.RGBA {
	bw, bh, scale := koiPixelGrid(w, h)
	src := koiSidePixelSprite(variety, direction, wag, bw, bh)
	return scalePixelSprite(src, w, h, scale)
}

func koiSidePixelSprite(variety, direction, wag, w, h int) *image.RGBA {
	p := KoiPatterns[variety%len(KoiPatterns)]
	base := p.Base
	spot := p.Spot
	spot2 := p.Spot2
	if spot.A == 0 {
		spot = base
	}
	if spot2.A == 0 {
		spot2 = base
	}
	fin := color.RGBA{0xe8, 0xe2, 0xd8, 255}
	belly := scaleRGB(base, 0.86)
	if p.Metallic {
		fin = color.RGBA{0xf6, 0xcf, 0x6a, 255}
		belly = color.RGBA{0xe2, 0xa2, 0x24, 255}
	}
	if variety >= 2*len(KoiPatterns) {
		base = color.RGBA{0xf4, 0xc5, 0x4d, 255}
		spot = color.RGBA{0xdc, 0x94, 0x29, 255}
		spot2 = color.RGBA{0xff, 0xf3, 0xbd, 255}
		fin = color.RGBA{0xf8, 0xe1, 0x8d, 255}
		belly = color.RGBA{0xe0, 0x9c, 0x2a, 255}
	}
	eye := color.RGBA{0x10, 0x10, 0x10, 255}

	shape := image.NewRGBA(image.Rect(0, 0, w, h))
	wave := math.Sin(float64(wag) / 8 * 2 * math.Pi)
	length := float64(max(1, w-3))
	midY := float64(h) * 0.54

	for y := 1; y < h-1; y++ {
		for x := 1; x < w-1; x++ {
			u := (float64(x) - 1.0) / length // 0 (tail tip) .. 1 (snout)
			v := (float64(y) - midY) / float64(max(1, h-2))
			// Subtle vertical tail undulation in side view.
			tailBend := wave * 0.14 * math.Pow(math.Max(0, 1-u*1.3), 1.8)
			vc := v - tailBend

			// Forked caudal (tail) fin on the left (u in 0..0.24).
			if u >= 0.0 && u < 0.24 {
				t := (0.24 - u) / 0.24
				halfTail := 0.11 + t*0.34
				forkGap := 0.0
				if t > 0.45 {
					forkGap = (t - 0.45) * 0.32
				}
				if math.Abs(vc) <= halfTail && math.Abs(vc) >= forkGap {
					shape.SetRGBA(x, y, fin)
					continue
				}
			}

			// Arched dorsal fin along the back (u in 0.34..0.68, above body).
			if u >= 0.34 && u <= 0.68 {
				dt := (u - 0.34) / 0.34
				dorsalTop := -0.24 - 0.20*math.Sin(math.Pi*dt)
				if v >= dorsalTop && v <= -0.14 {
					shape.SetRGBA(x, y, fin)
					continue
				}
			}

			// Lower pectoral/ventral fin (u in 0.52..0.72, below belly).
			if u >= 0.52 && u <= 0.72 {
				ft := (u - 0.52) / 0.20
				finBot := 0.22 + 0.17*math.Sin(math.Pi*ft) + wave*0.04
				if v >= 0.14 && v <= finBot {
					shape.SetRGBA(x, y, fin)
					continue
				}
			}

			// Plump side-view koi body (u in 0.18..0.96).
			if u < 0.18 || u > 0.96 {
				continue
			}
			bx := (u - 0.18) / 0.78
			var topH, botH float64
			if bx < 0.64 {
				k := math.Pow(math.Sin(math.Pi/2*bx/0.64), 0.75)
				topH = 0.28 * k
				botH = 0.24 * k
			} else {
				k := math.Sqrt(math.Max(0, 1-math.Pow((bx-0.64)/0.36, 2)))
				topH = 0.28 * k
				botH = 0.24 * k
			}
			if vc < -topH || vc > botH {
				continue
			}

			c := base
			// Nishikigoi dorsal/flank markings.
			if vc < botH*0.45 {
				for idx, sp := range p.Spots {
					du := (u - sp[0]) / (sp[2] * 0.26)
					dv := (vc + topH*0.3) / (sp[2] * 0.36)
					if du*du+dv*dv < 1.0+0.15*math.Sin(float64(idx)*2.1+u*12) {
						c = spot
						break
					}
				}
				for _, sp := range p.Spots2 {
					du := (u - sp[0]) / (sp[2] * 0.22)
					dv := (vc + topH*0.2) / (sp[2] * 0.30)
					if du*du+dv*dv < 1.0 {
						c = spot2
						break
					}
				}
			} else {
				c = belly
			}

			// Side eye near snout (upper-front head).
			if math.Hypot((u-0.84)/0.055, (vc+0.06)/0.11) < 1.0 {
				c = eye
			}
			// Tiny bright highlight on top of back.
			if vc < -topH*0.55 && u > 0.35 && u < 0.78 {
				c = scaleRGB(c, 1.12)
			}
			shape.SetRGBA(x, y, c)
		}
	}

	return outlineAndFlip(shape, direction == 1)
}

// CatSprite renders a cute pixel-art side-view walking cat.
func CatSprite(variety, direction, wag, w, h int) *image.RGBA {
	bw, bh, scale := koiPixelGrid(w, h)
	src := catPixelSprite(variety, direction, wag, bw, bh)
	return scalePixelSprite(src, w, h, scale)
}

var catPalettes = []struct {
	body, patch, ear, eye color.RGBA
}{
	// Calico (三毛)
	{color.RGBA{0xf5, 0xf1, 0xe8, 255}, color.RGBA{0xd9, 0x73, 0x2b, 255}, color.RGBA{0x2b, 0x26, 0x26, 255}, color.RGBA{0x18, 0x18, 0x18, 255}},
	// Orange tabby (茶トラ)
	{color.RGBA{0xe8, 0x92, 0x3b, 255}, color.RGBA{0xc4, 0x62, 0x1e, 255}, color.RGBA{0xf5, 0xd4, 0xa8, 255}, color.RGBA{0x18, 0x18, 0x18, 255}},
	// Black cat (黒猫)
	{color.RGBA{0x2d, 0x2e, 0x38, 255}, color.RGBA{0x42, 0x45, 0x54, 255}, color.RGBA{0xd9, 0x84, 0x94, 255}, color.RGBA{0xf6, 0xd5, 0x4a, 255}},
	// Tuxedo (ハチワレ)
	{color.RGBA{0x2b, 0x2d, 0x36, 255}, color.RGBA{0xf4, 0xf4, 0xf6, 255}, color.RGBA{0x2b, 0x2d, 0x36, 255}, color.RGBA{0x6b, 0xd6, 0x8a, 255}},
	// White cat (白猫)
	{color.RGBA{0xf6, 0xf6, 0xf9, 255}, color.RGBA{0xdc, 0xdf, 0xe8, 255}, color.RGBA{0xf0, 0xa8, 0xb8, 255}, color.RGBA{0x3a, 0x7e, 0xd8, 255}},
}

func catPixelSprite(variety, direction, wag, w, h int) *image.RGBA {
	pal := catPalettes[variety%len(catPalettes)]
	shape := image.NewRGBA(image.Rect(0, 0, w, h))

	// Normalized coordinates on [0..1] x [0..1], facing right.
	step := math.Sin(float64(wag) / 8 * 2 * math.Pi)
	tailWag := math.Sin(float64(wag)/8*2*math.Pi) * 0.08

	for y := 1; y < h-1; y++ {
		for x := 1; x < w-1; x++ {
			u := float64(x) / float64(w)
			v := float64(y) / float64(h)

			// Raised curved tail on the left (u in 0.08..0.28, v in 0.14..0.58).
			if u >= 0.08 && u <= 0.28 && v >= 0.14 && v <= 0.62 {
				tx := 0.24 - 0.12*math.Sin((0.62-v)/0.48*math.Pi*0.85) + tailWag
				if math.Abs(u-tx) <= 0.048 {
					shape.SetRGBA(x, y, pal.body)
					continue
				}
			}

			// Pointed ears on top of head (u in 0.62..0.84, v in 0.10..0.34).
			if v >= 0.10 && v <= 0.34 {
				t := (v - 0.10) / 0.24
				if math.Abs(u-0.67) <= 0.02+t*0.045 || math.Abs(u-0.80) <= 0.02+t*0.045 {
					shape.SetRGBA(x, y, pal.ear)
					continue
				}
			}

			// Round head (center u=0.74, v=0.40).
			if math.Hypot((u-0.74)/0.14, (v-0.41)/0.21) <= 1.0 {
				c := pal.body
				if math.Hypot((u-0.80)/0.032, (v-0.38)/0.065) <= 1.0 {
					c = pal.eye
				} else if u > 0.84 && v > 0.42 && v < 0.50 {
					c = color.RGBA{0xec, 0x90, 0xa0, 255} // tiny nose
				}
				shape.SetRGBA(x, y, c)
				continue
			}

			// Compact body (u in 0.24..0.68, v in 0.38..0.72).
			if math.Hypot((u-0.47)/0.24, (v-0.55)/0.18) <= 1.0 {
				c := pal.body
				if u > 0.34 && u < 0.56 && v < 0.56 {
					c = pal.patch
				}
				shape.SetRGBA(x, y, c)
				continue
			}

			// Animated walking legs (v in 0.66..0.90).
			if v >= 0.66 && v <= 0.90 {
				backLegX := 0.32 + step*0.045
				backLeg2X := 0.40 - step*0.045
				frontLegX := 0.58 - step*0.045
				frontLeg2X := 0.66 + step*0.045
				if math.Abs(u-backLegX) <= 0.038 || math.Abs(u-backLeg2X) <= 0.035 ||
					math.Abs(u-frontLegX) <= 0.038 || math.Abs(u-frontLeg2X) <= 0.035 {
					shape.SetRGBA(x, y, pal.body)
					continue
				}
			}
		}
	}

	return outlineAndFlip(shape, direction == 1)
}

// VehicleSprite renders a pixel-art Japanese police car, fire truck, or ambulance.
func VehicleSprite(variety, direction, wag, w, h int) *image.RGBA {
	bw, bh, scale := koiPixelGrid(w, h)
	src := vehiclePixelSprite(variety, direction, wag, bw, bh)
	return scalePixelSprite(src, w, h, scale)
}

func vehiclePixelSprite(variety, direction, wag, w, h int) *image.RGBA {
	kind := variety % 3 // 0: police, 1: fire truck, 2: ambulance
	shape := image.NewRGBA(image.Rect(0, 0, w, h))

	white := color.RGBA{0xf4, 0xf6, 0xf9, 255}
	black := color.RGBA{0x20, 0x24, 0x2d, 255}
	red := color.RGBA{0xe5, 0x2d, 0x27, 255}
	brightRed := color.RGBA{0xff, 0x4b, 0x45, 255}
	amber := color.RGBA{0xff, 0xd1, 0x47, 255}
	glass := color.RGBA{0x76, 0xb8, 0xe8, 255}
	silver := color.RGBA{0xc4, 0xcc, 0xd6, 255}
	tire := color.RGBA{0x1c, 0x1e, 0x24, 255}
	flashOn := (wag % 4) < 2
	sirenColor := color.RGBA{0x99, 0x20, 0x20, 255}
	if flashOn {
		sirenColor = brightRed
	}
	if kind == 0 && !flashOn {
		sirenColor = color.RGBA{0x3b, 0x82, 0xf6, 255}
	}

	for y := 1; y < h-1; y++ {
		for x := 1; x < w-1; x++ {
			u := float64(x) / float64(w)
			v := float64(y) / float64(h)

			// Wheels (common to all 3 vehicles).
			wheelDist1 := math.Hypot((u-0.28)/0.09, (v-0.80)/0.16)
			wheelDist2 := math.Hypot((u-0.74)/0.09, (v-0.80)/0.16)
			if wheelDist1 <= 1.0 || wheelDist2 <= 1.0 {
				if wheelDist1 <= 0.45 || wheelDist2 <= 0.45 {
					shape.SetRGBA(x, y, silver)
				} else {
					shape.SetRGBA(x, y, tire)
				}
				continue
			}

			switch kind {
			case 0: // Japanese Police Car (パトカー: white roof/upper, black lower, red siren)
				if u >= 0.44 && u <= 0.56 && v >= 0.10 && v <= 0.24 {
					shape.SetRGBA(x, y, sirenColor)
					continue
				}
				if u >= 0.28 && u <= 0.72 && v >= 0.24 && v <= 0.48 {
					if u >= 0.34 && u <= 0.66 && v >= 0.28 && v <= 0.45 {
						shape.SetRGBA(x, y, glass)
					} else {
						shape.SetRGBA(x, y, white)
					}
					continue
				}
				if u >= 0.12 && u <= 0.90 && v >= 0.48 && v <= 0.78 {
					if u >= 0.85 && v <= 0.62 {
						shape.SetRGBA(x, y, amber) // headlight
					} else if v >= 0.60 {
						shape.SetRGBA(x, y, black)
					} else {
						shape.SetRGBA(x, y, white)
					}
				}
			case 1: // Fire Truck (消防車: red body, silver roof ladder, flashing red beacon)
				if u >= 0.66 && u <= 0.78 && v >= 0.10 && v <= 0.24 {
					shape.SetRGBA(x, y, sirenColor)
					continue
				}
				// Silver ladder along the top rear.
				if u >= 0.14 && u <= 0.64 && v >= 0.16 && v <= 0.28 {
					shape.SetRGBA(x, y, silver)
					continue
				}
				if u >= 0.12 && u <= 0.90 && v >= 0.28 && v <= 0.78 {
					if u >= 0.68 && u <= 0.86 && v >= 0.33 && v <= 0.52 {
						shape.SetRGBA(x, y, glass)
					} else if u >= 0.86 && v >= 0.58 && v <= 0.70 {
						shape.SetRGBA(x, y, amber)
					} else if u >= 0.20 && u <= 0.56 && v >= 0.44 && v <= 0.62 {
						shape.SetRGBA(x, y, silver) // equipment shutter
					} else {
						shape.SetRGBA(x, y, red)
					}
				}
			default: // Ambulance (救急車: white van, red stripe + cross, flashing roof beacon)
				if u >= 0.58 && u <= 0.72 && v >= 0.10 && v <= 0.24 {
					shape.SetRGBA(x, y, sirenColor)
					continue
				}
				if u >= 0.12 && u <= 0.90 && v >= 0.24 && v <= 0.78 {
					if u >= 0.68 && u <= 0.86 && v >= 0.30 && v <= 0.50 {
						shape.SetRGBA(x, y, glass)
					} else if u >= 0.86 && v >= 0.56 && v <= 0.68 {
						shape.SetRGBA(x, y, amber)
					} else if v >= 0.56 && v <= 0.64 {
						shape.SetRGBA(x, y, red) // red stripe
					} else if (u >= 0.35 && u <= 0.43 && v >= 0.32 && v <= 0.50) ||
						(u >= 0.30 && u <= 0.48 && v >= 0.38 && v <= 0.44) {
						shape.SetRGBA(x, y, red) // red cross
					} else {
						shape.SetRGBA(x, y, white)
					}
				}
			}
		}
	}

	return outlineAndFlip(shape, direction == 1)
}

func outlineAndFlip(shape *image.RGBA, flipX bool) *image.RGBA {
	b := shape.Bounds()
	w, h := b.Dx(), b.Dy()
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			c := shape.RGBAAt(x, y)
			if c.A == 0 {
				for _, d := range []image.Point{{-1, 0}, {1, 0}, {0, -1}, {0, 1}} {
					nx, ny := x+d.X, y+d.Y
					if nx >= 0 && ny >= 0 && nx < w && ny < h && shape.RGBAAt(nx, ny).A != 0 {
						c = koiOutline
						break
					}
				}
			}
			dx := x
			if flipX {
				dx = w - 1 - x
			}
			img.SetRGBA(dx, y, c)
		}
	}
	return img
}

func scalePixelSprite(source *image.RGBA, w, h, scale int) *image.RGBA {
	bw, bh := source.Bounds().Dx(), source.Bounds().Dy()
	out := image.NewRGBA(image.Rect(0, 0, w, h))
	if w < bw || h < bh {
		for y := 0; y < h; y++ {
			for x := 0; x < w; x++ {
				out.SetRGBA(x, y, source.RGBAAt(x*bw/w, y*bh/h))
			}
		}
		return out
	}
	ox, oy := (w-bw*scale)/2, (h-bh*scale)/2
	for y := 0; y < bh*scale; y++ {
		for x := 0; x < bw*scale; x++ {
			out.SetRGBA(ox+x, oy+y, source.RGBAAt(x/scale, y/scale))
		}
	}
	return out
}

// Codex 8x9 spritesheet cache.
const (
	codexAtlasCols = 8
	codexAtlasRows = 9
)

type codexAtlasEntry struct {
	img   *image.RGBA
	cellW int
	cellH int
	crop  image.Rectangle // shared tight non-transparent bounding box across running rows
}

var (
	codexAtlasMu    sync.Mutex
	codexAtlasCache = map[string]*codexAtlasEntry{}
)

func loadCodexAtlas(petID, petsDir string) *codexAtlasEntry {
	if petsDir == "" {
		petsDir = DefaultCodexPetsDir()
	}
	cacheKey := petsDir + "\x00" + petID
	codexAtlasMu.Lock()
	if entry, ok := codexAtlasCache[cacheKey]; ok {
		codexAtlasMu.Unlock()
		return entry
	}
	codexAtlasMu.Unlock()

	var found *CodexPetInfo
	for _, p := range DiscoverCodexPets(petsDir) {
		if p.ID == petID {
			cp := p
			found = &cp
			break
		}
	}
	if found == nil {
		return nil
	}
	sheetPath := filepath.Join(found.Dir, filepath.Clean(found.SpritesheetPath))
	f, err := os.Open(sheetPath)
	if err != nil {
		return nil
	}
	defer func() { _ = f.Close() }()

	decoded, _, err := image.Decode(f)
	if err != nil {
		return nil
	}
	b := decoded.Bounds()
	rgba := image.NewRGBA(image.Rect(0, 0, b.Dx(), b.Dy()))
	for y := 0; y < b.Dy(); y++ {
		for x := 0; x < b.Dx(); x++ {
			rgba.Set(x, y, decoded.At(b.Min.X+x, b.Min.Y+y))
		}
	}
	cellW := b.Dx() / codexAtlasCols
	cellH := b.Dy() / codexAtlasRows
	if cellW <= 0 || cellH <= 0 {
		return nil
	}

	// Compute a shared tight bounding box across running-right (row 1) & running-left (row 2)
	// so the summoned pet fills the sidebar band crisply without jittering between frames.
	crop := image.Rect(cellW, cellH, 0, 0)
	for _, row := range []int{1, 2} {
		for col := 0; col < codexAtlasCols; col++ {
			ox, oy := col*cellW, row*cellH
			for y := 0; y < cellH; y++ {
				for x := 0; x < cellW; x++ {
					if rgba.RGBAAt(ox+x, oy+y).A > 16 {
						if x < crop.Min.X {
							crop.Min.X = x
						}
						if y < crop.Min.Y {
							crop.Min.Y = y
						}
						if x+1 > crop.Max.X {
							crop.Max.X = x + 1
						}
						if y+1 > crop.Max.Y {
							crop.Max.Y = y + 1
						}
					}
				}
			}
		}
	}
	if crop.Empty() {
		crop = image.Rect(0, 0, cellW, cellH)
	}

	entry := &codexAtlasEntry{img: rgba, cellW: cellW, cellH: cellH, crop: crop}
	codexAtlasMu.Lock()
	codexAtlasCache[cacheKey] = entry
	codexAtlasMu.Unlock()
	return entry
}

// CodexPetSprite extracts an animated frame from a Codex 8x9 pet spritesheet
// (row 1 = running-right, row 2 = running-left) and fits it cleanly into (w, h).
func CodexPetSprite(petID string, direction, wag, w, h int, petsDir string) *image.RGBA {
	entry := loadCodexAtlas(petID, petsDir)
	if entry == nil || w <= 0 || h <= 0 {
		return nil
	}
	row := 1 // running-right
	if direction == 1 {
		row = 2 // running-left
	}
	col := wag % codexAtlasCols
	if col < 0 {
		col += codexAtlasCols
	}
	srcRect := entry.crop.Add(image.Pt(col*entry.cellW, row*entry.cellH))
	sw, sh := srcRect.Dx(), srcRect.Dy()
	if sw <= 0 || sh <= 0 {
		return nil
	}

	// Preserve aspect ratio, fitting inside (w, h) centered.
	scaleX := float64(w) / float64(sw)
	scaleY := float64(h) / float64(sh)
	scale := math.Min(scaleX, scaleY)
	dstW := max(1, int(math.Round(float64(sw)*scale)))
	dstH := max(1, int(math.Round(float64(sh)*scale)))
	ox := (w - dstW) / 2
	oy := (h - dstH) / 2

	out := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < dstH; y++ {
		sy0 := srcRect.Min.Y + y*sh/dstH
		sy1 := max(sy0+1, srcRect.Min.Y+(y+1)*sh/dstH)
		for x := 0; x < dstW; x++ {
			sx0 := srcRect.Min.X + x*sw/dstW
			sx1 := max(sx0+1, srcRect.Min.X+(x+1)*sw/dstW)
			var rs, gs, bs, as, count uint64
			for sy := sy0; sy < sy1; sy++ {
				for sx := sx0; sx < sx1; sx++ {
					c := entry.img.RGBAAt(sx, sy)
					rs += uint64(c.R)
					gs += uint64(c.G)
					bs += uint64(c.B)
					as += uint64(c.A)
					count++
				}
			}
			if count == 0 || as == 0 {
				continue
			}
			out.SetRGBA(ox+x, oy+y, color.RGBA{
				R: uint8(rs / count),
				G: uint8(gs / count),
				B: uint8(bs / count),
				A: uint8(as / count),
			})
		}
	}
	return out
}
