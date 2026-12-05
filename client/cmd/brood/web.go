package main

import (
	"fmt"
	"net/url"
	"strings"
)

type webRequest struct{}

func runWeb(backend *backend, _ webRequest) int {
	endpoint := ""
	if backend != nil && backend.remote {
		endpoint = backend.gateway.Address
	} else if runtime, err := readDaemonRuntime(); err == nil {
		if runtime.WebURL != "" {
			fmt.Println(runtime.WebURL)
			return 0
		}
		endpoint = runtime.Endpoint
	}

	webURL, err := browserURL(endpoint)
	if err != nil {
		fmt.Println("brood web: cannot determine the selected daemon UI:", err)
		return 1
	}
	fmt.Println(webURL)
	return 0
}

func browserURL(endpoint string) (string, error) {
	parsed, err := url.Parse(strings.TrimSpace(endpoint))
	if err != nil || parsed.Host == "" {
		return "", fmt.Errorf("invalid gateway endpoint %q", endpoint)
	}
	switch parsed.Scheme {
	case "ws":
		parsed.Scheme = "http"
	case "wss":
		parsed.Scheme = "https"
	default:
		return "", fmt.Errorf("invalid gateway endpoint %q", endpoint)
	}
	parsed.Path = "/"
	parsed.RawQuery = ""
	parsed.Fragment = ""
	return parsed.String(), nil
}
