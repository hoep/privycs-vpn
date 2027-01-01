package main

import "strings"

// parseSigningRequirement reads the output of "codesign -d -r-". It returns ""
// unless the requirement ties the app to a developer account.
func parseSigningRequirement(out string) string {
	for _, line := range strings.Split(out, "\n") {
		_, req, ok := strings.Cut(line, "designated => ")
		if !ok {
			continue
		}
		req = strings.TrimSpace(req)
		if strings.Contains(req, "anchor apple generic") &&
			strings.Contains(req, "certificate leaf[subject.OU]") &&
			strings.Contains(req, "identifier ") {
			return req
		}
	}
	return ""
}
