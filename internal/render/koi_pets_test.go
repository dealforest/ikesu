package render

import (
	"image"
	"image/color"
	"image/png"
	"os"
	"path/filepath"
	"testing"
)

func countOpaquePixels(img *image.RGBA) int {
	n := 0
	b := img.Bounds()
	for y := b.Min.Y; y < b.Max.Y; y++ {
		for x := b.Min.X; x < b.Max.X; x++ {
			if img.RGBAAt(x, y).A > 0 {
				n++
			}
		}
	}
	return n
}

func TestSideViewKoiCatAndVehiclesRenderNonEmptyAndDistinct(t *testing.T) {
	w, h := 48, 16
	koiRight := KoiSideSprite(0, 0, 0, w, h)
	koiLeft := KoiSideSprite(0, 1, 0, w, h)
	if countOpaquePixels(koiRight) < 40 {
		t.Fatalf("side-view koi rendered too few pixels: %d", countOpaquePixels(koiRight))
	}
	if countOpaquePixels(koiLeft) != countOpaquePixels(koiRight) {
		t.Fatalf("mirrored side-view koi pixel count mismatch: left=%d right=%d", countOpaquePixels(koiLeft), countOpaquePixels(koiRight))
	}

	for v := 0; v < 5; v++ {
		cat := CatSprite(v, v%2, v, w, h)
		if countOpaquePixels(cat) < 40 {
			t.Fatalf("cat variety %d rendered too few pixels: %d", v, countOpaquePixels(cat))
		}
	}

	// Police (0), Fire truck (1), Ambulance (2)
	for v := 0; v < 3; v++ {
		veh := VehicleSprite(v, 0, 0, w, h)
		if countOpaquePixels(veh) < 40 {
			t.Fatalf("vehicle variety %d rendered too few pixels: %d", v, countOpaquePixels(veh))
		}
	}
}

func TestCodexPetsDiscoveryCyclingAndSpriteDecode(t *testing.T) {
	dir := t.TempDir()
	petDir := filepath.Join(dir, "mini-bot")
	if err := os.MkdirAll(petDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(petDir, "pet.json"), []byte(`{
		"id": "mini-bot",
		"displayName": "MiniBot",
		"spritesheetPath": "spritesheet.png"
	}`), 0o644); err != nil {
		t.Fatal(err)
	}

	// Create a minimal 8x9 atlas (each cell 16x16 = 128x144) with colored pixels in rows 1 and 2.
	atlas := image.NewRGBA(image.Rect(0, 0, 128, 144))
	for row := 1; row <= 2; row++ {
		c := color.RGBA{0x3b, 0x82, 0xf6, 0xff}
		if row == 2 {
			c = color.RGBA{0xef, 0x44, 0x44, 0xff}
		}
		for col := 0; col < 8; col++ {
			for y := 4; y < 12; y++ {
				for x := 4; x < 12; x++ {
					atlas.SetRGBA(col*16+x, row*16+y, c)
				}
			}
		}
	}
	f, err := os.Create(filepath.Join(petDir, "spritesheet.png"))
	if err != nil {
		t.Fatal(err)
	}
	if err := png.Encode(f, atlas); err != nil {
		t.Fatal(err)
	}
	_ = f.Close()

	pets := DiscoverCodexPets(dir)
	if len(pets) != 1 || pets[0].ID != "mini-bot" || pets[0].DisplayName != "MiniBot" {
		t.Fatalf("unexpected discovered pets: %+v", pets)
	}

	if got := NextKoiTheme(KoiThemeKoi, dir); got != KoiThemeCat {
		t.Fatalf("koi -> %q, want cat", got)
	}
	if got := NextKoiTheme(KoiThemeCat, dir); got != KoiThemeVehicles {
		t.Fatalf("cat -> %q, want vehicles", got)
	}
	if got := NextKoiTheme(KoiThemeVehicles, dir); got != "codex:mini-bot" {
		t.Fatalf("vehicles -> %q, want codex:mini-bot", got)
	}
	if got := NextKoiTheme("codex:mini-bot", dir); got != KoiThemeKoi {
		t.Fatalf("codex:mini-bot -> %q, want koi", got)
	}

	right := SidebarPetSprite("codex:mini-bot", 0, 0, 2, 48, 16, dir)
	left := SidebarPetSprite("codex:mini-bot", 0, 1, 2, 48, 16, dir)
	if countOpaquePixels(right) == 0 || countOpaquePixels(left) == 0 {
		t.Fatalf("expected non-empty codex pet frames, got right=%d left=%d", countOpaquePixels(right), countOpaquePixels(left))
	}

	// Missing pet falls back gracefully to side-view koi.
	fallback := SidebarPetSprite("codex:does-not-exist", 0, 0, 0, 48, 16, dir)
	if countOpaquePixels(fallback) < 40 {
		t.Fatalf("expected fallback side-view koi for missing codex pet, got %d pixels", countOpaquePixels(fallback))
	}
}
