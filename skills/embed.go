// Package skills bundles the teammate instructions with the native installer.
package skills

import (
	"bytes"
	"crypto/sha256"
	"embed"
	"encoding/hex"
	"strings"
)

// Files is deliberately limited to the two teammate roles. Admin instructions
// are not installed on teammate machines.
//
//go:embed requester/SKILL.md recipient/SKILL.md
var Files embed.FS

//go:embed shipped.txt
var shipped string

// Shipped reports whether content is a skill as this or an earlier version
// installed it. Anything else was edited by its owner.
func Shipped(role string, content []byte) bool {
	sum := sha256.Sum256(bytes.ReplaceAll(content, []byte("\r\n"), []byte("\n")))
	return strings.Contains(shipped, hex.EncodeToString(sum[:])+" "+role+"\n")
}
