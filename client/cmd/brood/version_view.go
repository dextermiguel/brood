package main

// versionView keeps /version visible until the user dismisses it. The ready
// handshake supplies an immediate server version; the explicit request refreshes
// it in case the terminal reconnected after a daemon update.
func (m model) versionView() string {
	server := m.serverVersion
	if server == "" {
		server = "unknown"
	}
	rows := []string{
		userStyle.Render("Build information"),
		"",
		"  " + commandStyle.Render("Terminal") + "  " + version,
		"  " + commandStyle.Render("Server") + "    " + server,
	}
	if !packagedBuild {
		rows = append(rows, "", hintStyle.Render("Source build · update checks disabled (packaged installs announce releases and support /update or brood update)"))
	} else if m.updateAvailable != "" {
		rows = append(rows, "", agentUnreadStyle.Render(m.updateAvailable+" available — /update or brood update"))
	} else if m.updateReady {
		rows = append(rows, "", agentUnreadStyle.Render(updateReadyNotice))
	}
	right := ""
	if m.versionRefreshing {
		right = "refreshing…"
	}
	if m.versionError != "" {
		rows = append(rows, "", toolRunningStyle.Render("Could not refresh server version: "+m.versionError))
		right = "refresh failed"
	}
	return m.overlayFrame(rows, 0, "any key closes", "version", right)
}
