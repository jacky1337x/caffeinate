// Command relay pairs two authenticated WebSockets for an opaque, live session.
package main

import (
	"crypto/tls"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"regexp"
	"time"
)

var tokenPattern = regexp.MustCompile(`^[a-zA-Z0-9_-]{32,128}$`)

func loopbackOnly(addr string) bool {
	ap, err := netip.ParseAddrPort(addr)
	return err == nil && ap.Addr().IsLoopback()
}

func main() {
	flags := flag.NewFlagSet("relay", flag.ContinueOnError)
	listen := flags.String("listen", "127.0.0.1:8787", "listen address (loopback only unless TLS is configured)")
	cert := flags.String("cert", "", "TLS certificate chain file")
	key := flags.String("key", "", "TLS private key file")
	limit := flags.Int("max-routes", 64, "maximum simultaneous phone routes (1–1024)")
	// Avoid echoing arbitrary command-line input on errors.
	flags.SetOutput(io.Discard)
	if err := flags.Parse(os.Args[1:]); err != nil || flags.NArg() != 0 {
		flags.SetOutput(os.Stderr)
		flags.Usage()
		if err == flag.ErrHelp {
			return
		}
		os.Exit(2)
	}
	token := os.Getenv("CAFFEINATE_RELAY_TOKEN")
	if !tokenPattern.MatchString(token) {
		log.Fatal("set CAFFEINATE_RELAY_TOKEN to a random 32–128 character base64url token without padding")
	}
	if *limit < 1 || *limit > 1024 {
		log.Fatal("invalid route limit")
	}
	var config *tls.Config
	if *cert != "" || *key != "" {
		pair, err := tls.LoadX509KeyPair(*cert, *key)
		if err != nil {
			log.Fatal("could not load TLS certificate and key")
		}
		config = &tls.Config{
			Certificates: []tls.Certificate{pair},
			MinVersion:   tls.VersionTLS12,
			NextProtos:   []string{"http/1.1"},
		}
	} else if !loopbackOnly(*listen) {
		log.Fatal("plaintext requires a literal loopback address; supply -cert and -key for other listeners")
	}
	listener, err := net.Listen("tcp", *listen)
	if err != nil {
		log.Fatal("could not open listener")
	}
	if config != nil {
		listener = tls.NewListener(listener, config)
	}
	server := &http.Server{
		Handler:           newRelay(token, *limit),
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       15 * time.Second,
		WriteTimeout:      10 * time.Second,
		MaxHeaderBytes:    8192,
		ErrorLog:          log.New(io.Discard, "", 0),
	}
	fmt.Printf("listening %s\n", listener.Addr())
	if err := server.Serve(listener); err != http.ErrServerClosed {
		log.Fatal("listener stopped")
	}
}
