package main

import (
	"image/color"

	"github.com/fogleman/gg"
	"github.com/fogleman/ln/ln"
	"github.com/golang/freetype/truetype"
	"golang.org/x/image/font/gofont/gobold"
)

func writeShareImage(filename string, paths ln.Paths) error {
	const (
		imageWidth  = 1200
		imageHeight = 630
	)
	canvas := gg.NewContext(imageWidth, imageHeight)
	background := gg.NewLinearGradient(110, 130, 1140, 640)
	background.AddColorStop(0, color.NRGBA{R: 15, G: 27, B: 41, A: 255})
	background.AddColorStop(1, color.NRGBA{R: 21, G: 49, B: 61, A: 255})
	canvas.SetFillStyle(background)
	canvas.DrawRectangle(0, 0, imageWidth, imageHeight)
	canvas.Fill()

	drawShareTerrain(canvas, paths)
	if err := drawShareWordmark(canvas); err != nil {
		return err
	}
	return canvas.SavePNG(filename)
}

func drawShareTerrain(canvas *gg.Context, paths ln.Paths) {
	stroke := gg.NewLinearGradient(210, 615, 1165, 388)
	stroke.AddColorStop(0, color.NRGBA{R: 143, G: 179, B: 197, A: 0})
	stroke.AddColorStop(.30, color.NRGBA{R: 143, G: 179, B: 197, A: 62})
	stroke.AddColorStop(.76, color.NRGBA{R: 146, G: 201, B: 202, A: 174})
	stroke.AddColorStop(1, color.NRGBA{R: 139, G: 203, B: 202, A: 106})
	canvas.SetStrokeStyle(stroke)
	canvas.SetLineWidth(1.6)
	canvas.SetLineCapRound()
	canvas.SetLineJoinRound()

	const scale = 1.87
	for _, path := range paths {
		canvas.NewSubPath()
		for _, point := range path {
			canvas.LineTo(36+scale*point.X, 288+scale*(height-point.Y))
		}
	}
	canvas.Stroke()
}

func drawShareWordmark(canvas *gg.Context) error {
	typeface, err := truetype.Parse(gobold.TTF)
	if err != nil {
		return err
	}
	face := truetype.NewFace(typeface, &truetype.Options{Size: 92})
	defer face.Close()

	canvas.SetHexColor("#81dac6")
	canvas.DrawRoundedRectangle(96, 205, 60, 60, 14)
	canvas.Fill()

	canvas.SetHexColor("#14343b")
	for index, barHeight := range []float64{14, 23, 33} {
		x := 113 + 10*float64(index)
		canvas.DrawRoundedRectangle(x, 253-barHeight, 6, barHeight, 2)
	}
	canvas.Fill()

	canvas.SetFontFace(face)
	canvas.SetHexColor("#f5f8fa")
	canvas.DrawString("PnLTrace", 180, 267)
	return nil
}
