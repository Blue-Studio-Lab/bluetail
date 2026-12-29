package main

import (
	"fmt"
	"strings"
)

// The picture a text console sends to the monitor, as terminal bytes: only the rows that changed.
type consoleFrame struct {
	rows, cols, x, y int
	line             []string
}

var vgaColour = [8]int{0, 4, 2, 6, 1, 5, 3, 7}

// readConsole understands Linux's /dev/vcsa (size, cursor, colours) and /dev/vcsu (the characters).
func readConsole(attr, uni []byte) (consoleFrame, bool) {
	if len(attr) < 4 {
		return consoleFrame{}, false
	}
	f := consoleFrame{rows: int(attr[0]), cols: int(attr[1]), x: int(attr[2]), y: int(attr[3])}
	n := f.rows * f.cols
	if n == 0 || len(attr) < 4+2*n || len(uni) < 4*n {
		return consoleFrame{}, false
	}
	for r := range f.rows {
		var b strings.Builder
		last := -1
		for c := range f.cols {
			i := r*f.cols + c
			if a := int(attr[4+2*i+1]); a != last {
				last = a
				fg, bg := 30+vgaColour[a&7], 40+vgaColour[a>>4&7]
				if a&8 != 0 {
					fg += 60
				}
				if a&0x77 == 7 && a&0x80 == 0 && a&8 == 0 {
					b.WriteString("\x1b[0m")
				} else {
					fmt.Fprintf(&b, "\x1b[0;%d;%dm", fg, bg)
				}
			}
			u := rune(uint32(uni[4*i]) | uint32(uni[4*i+1])<<8 | uint32(uni[4*i+2])<<16 | uint32(uni[4*i+3])<<24)
			if u < 0x20 || (u >= 0x7f && u < 0xa0) || u > 0x10ffff {
				u = ' '
			}
			b.WriteRune(u)
		}
		f.line = append(f.line, b.String())
	}
	return f, true
}

func (f consoleFrame) since(o consoleFrame) []byte {
	var b strings.Builder
	whole := o.rows != f.rows || o.cols != f.cols
	for r, l := range f.line {
		if whole || o.line[r] != l {
			fmt.Fprintf(&b, "\x1b[%d;1H%s", r+1, l)
		}
	}
	if b.Len() == 0 && f.x == o.x && f.y == o.y {
		return nil
	}
	fmt.Fprintf(&b, "\x1b[%d;%dH", f.y+1, f.x+1)
	return []byte(b.String())
}

// macToLinux turns the app's key codes (those of a Mac keyboard) into Linux ones.
var macToLinux = map[uint16]uint16{36: 28, 48: 15, 51: 14, 53: 1, 117: 111, 123: 105, 124: 106, 125: 108, 126: 103, 115: 102, 119: 107, 116: 104, 121: 109, 49: 57,
	0: 30, 11: 48, 8: 46, 2: 32, 14: 18, 3: 33, 5: 34, 4: 35, 34: 23, 38: 36, 40: 37, 37: 38, 46: 50, 45: 49, 31: 24, 35: 25, 12: 16, 15: 19, 1: 31, 17: 20, 32: 22, 9: 47, 13: 17, 7: 45, 16: 21, 6: 44,
	18: 2, 19: 3, 20: 4, 21: 5, 23: 6, 22: 7, 26: 8, 28: 9, 25: 10, 29: 11, 27: 12, 24: 13, 33: 26, 30: 27, 42: 43, 41: 39, 39: 40, 50: 41, 43: 51, 47: 52, 44: 53,
	122: 59, 120: 60, 99: 61, 118: 62, 96: 63, 97: 64, 98: 65, 100: 66, 101: 67, 109: 68, 103: 87, 111: 88}

const (
	plainKeys = "abcdefghijklmnopqrstuvwxyz1234567890-=[]\\;'`,./ \n\t"
	shiftKeys = "ABCDEFGHIJKLMNOPQRSTUVWXYZ!@#$%^&*()_+{}|:\"~<>?"
)

var plainCodes = []uint16{30, 48, 46, 32, 18, 33, 34, 35, 23, 36, 37, 38, 50, 49, 24, 25, 16, 19, 31, 20, 22, 47, 17, 45, 21, 44,
	2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 26, 27, 43, 39, 40, 41, 51, 52, 53, 57, 28, 15}

// usKey finds the key of a character on a US keyboard, which is the layout of the server's console.
func usKey(r rune) (code uint16, shift, ok bool) {
	if r > 0x7e {
		return 0, false, false
	}
	if i := strings.IndexRune(plainKeys, r); i >= 0 {
		return plainCodes[i], false, true
	}
	if i := strings.IndexRune(shiftKeys, r); i >= 0 {
		return plainCodes[i], true, true
	}
	return 0, false, false
}

// chordFor lists the keys to hold and the one to press. Control-Alt-Delete restarts a Linux machine
// at once, so it is refused here: a restart always goes through Face ID.
func chordFor(mac uint16, flags uint32) ([]uint16, uint16, bool) {
	k, ok := macToLinux[mac]
	if !ok || (k == 111 && flags&2 != 0) {
		return nil, 0, false
	}
	var hold []uint16
	for _, m := range [][2]uint16{{1, 42}, {2, 29}, {4, 56}} {
		if flags&uint32(m[0]) != 0 {
			hold = append(hold, m[1])
		}
	}
	return hold, k, true
}
