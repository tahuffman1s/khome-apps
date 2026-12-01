// wgconf applies a wg-quick style .conf to a running wireguard-go interface
// through its UAPI socket (/var/run/wireguard/<iface>.sock). It is a tiny
// stand-in for `wg setconf`: keys are converted from base64 to the hex the
// UAPI expects, endpoint hostnames are resolved, and the daemon's errno reply
// is checked so a rejected config is reported instead of silently ignored.
// On success it prints each peer's resolved endpoint IP, one per line.
//
// `wgconf get <iface>` prints the tunnel's live state instead, one key=value
// per line: handshake_age (seconds since the last handshake, -1 if none yet),
// rx_bytes, tx_bytes and endpoint.
//
// Build (from this directory):
//
//	CGO_ENABLED=0 GOOS=linux GOARCH=arm GOARM=5 go build -trimpath -ldflags="-s -w" -o ../../bin/wgconf-arm .
package main

import (
	"bufio"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"net"
	"os"
	"strings"
	"time"
)

type peer struct {
	lines []string
}

// endpoints collects resolved endpoint IPs; printed on success so the caller
// can route them outside the tunnel.
var endpoints []string

func keyHex(name, b64 string) (string, error) {
	raw, err := base64.StdEncoding.DecodeString(strings.TrimSpace(b64))
	if err != nil || len(raw) != 32 {
		return "", fmt.Errorf("%s is not a valid WireGuard key", name)
	}
	return hex.EncodeToString(raw), nil
}

func resolveEndpoint(ep string) (string, error) {
	host, port, err := net.SplitHostPort(ep)
	if err != nil {
		return "", fmt.Errorf("bad Endpoint %q: %v", ep, err)
	}
	if ip := net.ParseIP(host); ip != nil {
		return net.JoinHostPort(ip.String(), port), nil
	}
	var addrs []string
	for i := 0; i < 3; i++ {
		addrs, err = net.LookupHost(host)
		if err == nil && len(addrs) > 0 {
			break
		}
		time.Sleep(time.Second)
	}
	if err != nil || len(addrs) == 0 {
		return "", fmt.Errorf("cannot resolve Endpoint host %q: %v", host, err)
	}
	// Prefer IPv4: many e-readers have no IPv6 route.
	for _, a := range addrs {
		if ip := net.ParseIP(a); ip != nil && ip.To4() != nil {
			return net.JoinHostPort(a, port), nil
		}
	}
	return net.JoinHostPort(addrs[0], port), nil
}

func buildRequest(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()

	var iface []string
	var peers []*peer
	var cur *peer
	section := ""
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := sc.Text()
		if i := strings.IndexByte(line, '#'); i >= 0 {
			line = line[:i]
		}
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		switch strings.ToLower(line) {
		case "[interface]":
			section = "interface"
			continue
		case "[peer]":
			section = "peer"
			cur = &peer{}
			peers = append(peers, cur)
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			return "", fmt.Errorf("cannot parse line %q", line)
		}
		k = strings.ToLower(strings.TrimSpace(k))
		v = strings.TrimSpace(v)
		switch section {
		case "interface":
			switch k {
			case "privatekey":
				h, err := keyHex("PrivateKey", v)
				if err != nil {
					return "", err
				}
				iface = append(iface, "private_key="+h)
			case "listenport":
				iface = append(iface, "listen_port="+v)
			case "fwmark":
				iface = append(iface, "fwmark="+v)
			}
			// Address, DNS, MTU, etc. are handled by wg-ctl.sh.
		case "peer":
			switch k {
			case "publickey":
				h, err := keyHex("PublicKey", v)
				if err != nil {
					return "", err
				}
				// public_key must come first in a peer block.
				cur.lines = append([]string{"public_key=" + h, "replace_allowed_ips=true"}, cur.lines...)
			case "presharedkey":
				h, err := keyHex("PresharedKey", v)
				if err != nil {
					return "", err
				}
				cur.lines = append(cur.lines, "preshared_key="+h)
			case "endpoint":
				ep, err := resolveEndpoint(v)
				if err != nil {
					return "", err
				}
				cur.lines = append(cur.lines, "endpoint="+ep)
				if h, _, err := net.SplitHostPort(ep); err == nil {
					endpoints = append(endpoints, h)
				}
			case "persistentkeepalive":
				cur.lines = append(cur.lines, "persistent_keepalive_interval="+v)
			case "allowedips":
				for _, c := range strings.Split(v, ",") {
					if c = strings.TrimSpace(c); c != "" {
						cur.lines = append(cur.lines, "allowed_ip="+c)
					}
				}
			}
		}
	}
	if err := sc.Err(); err != nil {
		return "", err
	}

	var b strings.Builder
	b.WriteString("set=1\n")
	for _, l := range iface {
		b.WriteString(l + "\n")
	}
	b.WriteString("replace_peers=true\n")
	for i, p := range peers {
		if len(p.lines) == 0 || !strings.HasPrefix(p.lines[0], "public_key=") {
			return "", fmt.Errorf("[Peer] #%d has no PublicKey", i+1)
		}
		for _, l := range p.lines {
			b.WriteString(l + "\n")
		}
	}
	b.WriteString("\n")
	return b.String(), nil
}

func dial(ifaceName string) net.Conn {
	sock := "/var/run/wireguard/" + ifaceName + ".sock"
	conn, err := net.DialTimeout("unix", sock, 5*time.Second)
	if err != nil {
		fmt.Fprintln(os.Stderr, "connect", sock+":", err)
		os.Exit(1)
	}
	conn.SetDeadline(time.Now().Add(10 * time.Second))
	return conn
}

func get(ifaceName string) {
	conn := dial(ifaceName)
	defer conn.Close()
	if _, err := conn.Write([]byte("get=1\n\n")); err != nil {
		fmt.Fprintln(os.Stderr, "write:", err)
		os.Exit(1)
	}
	var newest int64
	var rx, tx int64
	endpoint := ""
	sc := bufio.NewScanner(conn)
	for sc.Scan() {
		k, v, _ := strings.Cut(sc.Text(), "=")
		switch k {
		case "last_handshake_time_sec":
			var n int64
			fmt.Sscan(v, &n)
			if n > newest {
				newest = n
			}
		case "rx_bytes":
			var n int64
			fmt.Sscan(v, &n)
			rx += n
		case "tx_bytes":
			var n int64
			fmt.Sscan(v, &n)
			tx += n
		case "endpoint":
			if endpoint == "" {
				endpoint = v
			}
		case "errno":
			if v != "0" {
				fmt.Fprintln(os.Stderr, "wireguard-go error:", v)
				os.Exit(1)
			}
			age := int64(-1)
			if newest > 0 {
				age = time.Now().Unix() - newest
			}
			fmt.Printf("handshake_age=%d\nrx_bytes=%d\ntx_bytes=%d\nendpoint=%s\n", age, rx, tx, endpoint)
			return
		}
	}
	fmt.Fprintln(os.Stderr, "no reply from wireguard-go")
	os.Exit(1)
}

func main() {
	if len(os.Args) == 3 && os.Args[1] == "get" {
		get(os.Args[2])
		return
	}
	if len(os.Args) != 3 {
		fmt.Fprintln(os.Stderr, "usage: wgconf <iface> <config.conf> | wgconf get <iface>")
		os.Exit(2)
	}
	ifaceName, confPath := os.Args[1], os.Args[2]

	req, err := buildRequest(confPath)
	if err != nil {
		fmt.Fprintln(os.Stderr, "config:", err)
		os.Exit(1)
	}

	conn := dial(ifaceName)
	defer conn.Close()

	if _, err := conn.Write([]byte(req)); err != nil {
		fmt.Fprintln(os.Stderr, "write:", err)
		os.Exit(1)
	}
	sc := bufio.NewScanner(conn)
	for sc.Scan() {
		line := sc.Text()
		if strings.HasPrefix(line, "errno=") {
			if line != "errno=0" {
				fmt.Fprintln(os.Stderr, "wireguard-go rejected the config:", line)
				os.Exit(1)
			}
			for _, e := range endpoints {
				fmt.Println(e)
			}
			return
		}
	}
	fmt.Fprintln(os.Stderr, "no reply from wireguard-go")
	os.Exit(1)
}
