package main

// hostForeignLogin describes a vendor CLI credential file on the terminal's
// machine. Brood Agent never reads or copies vendor CLI credential files to a
// daemon, so hostForeignLogins is intentionally empty; the type and lookup
// helper remain for negative regression checks.
type hostForeignLogin struct {
	provider string
	tool     string
	command  string
}

func hostForeignLogins() []hostForeignLogin {
	return nil
}

func hostForeignLoginFor(provider string) (hostForeignLogin, bool) {
	for _, login := range hostForeignLogins() {
		if login.provider == provider {
			return login, true
		}
	}
	return hostForeignLogin{}, false
}

// importableRemotely always reports false: Brood Agent never reads or copies
// any vendor CLI credential file from this machine to a daemon, even when
// connected to an older daemon that still sets Importable: true.
func importableRemotely(_ *authReport, _ string) bool {
	return false
}
