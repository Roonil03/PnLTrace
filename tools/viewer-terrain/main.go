// Run go -C tools/viewer-terrain run . ../../priv/viewer from the repo root.
package main

import (
	"fmt"
	"log"
	"math"
	"os"
	"path/filepath"
	"strings"

	"github.com/fogleman/ln/ln"
)

const (
	width   = 720
	height  = 200
	columns = 72
	rows    = 36
)

type terrain struct {
	*ln.Mesh
	grid ln.Paths
}

func (surface terrain) Paths() ln.Paths {
	return surface.grid
}

func newTerrain() terrain {
	var points [rows + 1][columns + 1]ln.Vector
	for row := range points {
		v := float64(row) / rows
		for column := range points[row] {
			u := 2*float64(column)/columns - 1
			x := 13 * u
			bank := 1.15 * math.Cos(2.8*u+0.45)
			depth := 5.5 + 3.1*(1-u*u)
			y := bank + (v-0.5)*depth
			z := 0.2*math.Sin(x*0.55+y*0.48) +
				2.8*hill(x, y, 5.1, 1.3, 3.25, 2.2) +
				1.9*hill(x, y, -4.4, -0.8, 3.9, 2.5) +
				1.0*hill(x, y, 10.0, -2.2, 3.0, 2.4)
			points[row][column] = ln.Vector{X: x, Y: y, Z: z}
		}
	}

	triangles := make([]*ln.Triangle, 0, rows*columns*2)
	for row := 0; row < rows; row++ {
		for column := 0; column < columns; column++ {
			a := points[row][column]
			b := points[row][column+1]
			c := points[row+1][column]
			d := points[row+1][column+1]
			triangles = append(triangles, ln.NewTriangle(a, b, d), ln.NewTriangle(a, d, c))
		}
	}

	var grid ln.Paths
	for row := 0; row <= rows; row += 3 {
		grid = append(grid, points[row][:])
	}
	for column := 0; column <= columns; column += 3 {
		meridian := make(ln.Path, 0, rows+1)
		for row := range points {
			meridian = append(meridian, points[row][column])
		}
		grid = append(grid, meridian)
	}
	return terrain{Mesh: ln.NewMesh(triangles), grid: grid}
}

func hill(x, y, centerX, centerY, spreadX, spreadY float64) float64 {
	dx := (x - centerX) / spreadX
	dy := (y - centerY) / spreadY
	return math.Exp(-dx*dx - dy*dy)
}

func main() {
	if len(os.Args) != 2 {
		log.Fatal("usage: viewer-terrain path/to/viewer")
	}

	scene := ln.Scene{}
	scene.Add(newTerrain())
	eye := ln.Vector{X: 6.5, Y: -29, Z: 11.5}
	center := ln.Vector{Z: 0.7}
	up := ln.Vector{Z: 1}
	paths := scene.Render(eye, center, up, width, height, 19, 0.1, 100, 0.05).Simplify(0.19)

	directory := os.Args[1]
	if err := os.WriteFile(filepath.Join(directory, "terrain.svg"), []byte(svg(paths)), 0o644); err != nil {
		log.Fatal(err)
	}
	if err := writeShareImage(filepath.Join(directory, "share.png"), paths); err != nil {
		log.Fatal(err)
	}
}

func svg(paths ln.Paths) string {
	var output strings.Builder
	fmt.Fprintf(&output, `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 %d %d">
  <!-- Artwork generated with github.com/fogleman/ln by tools/viewer-terrain. -->
  <defs>
    <linearGradient id="line" gradientUnits="userSpaceOnUse" x1="72" y1="154" x2="660" y2="60">
      <stop offset="0" stop-color="#8fb3c5" stop-opacity="0"/>
      <stop offset=".28" stop-color="#8fb3c5" stop-opacity=".23"/>
      <stop offset=".75" stop-color="#92c9ca" stop-opacity=".65"/>
      <stop offset="1" stop-color="#8bcbca" stop-opacity=".38"/>
    </linearGradient>
  </defs>
  <path fill="none" stroke="url(#line)" stroke-width=".82" stroke-linecap="round" stroke-linejoin="round" d="
`, width, height)

	for _, path := range paths {
		start := path[0]
		fmt.Fprintf(&output, "    M%.1f %.1f", start.X, height-start.Y)
		for _, point := range path[1:] {
			fmt.Fprintf(&output, " %.1f %.1f", point.X, height-point.Y)
		}
		output.WriteByte('\n')
	}
	output.WriteString("  \"/>\n</svg>\n")
	return output.String()
}
