//go:build ios

package mobile

import "tailscale.com/net/netmon"

// SetDefaultInterface passes the current system-selected interface to tsnet.
func (c *Client) SetDefaultInterface(name string) {
	netmon.UpdateLastKnownDefaultRouteInterface(name)
}
