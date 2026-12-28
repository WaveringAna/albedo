package cli

import (
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"math"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/terminalui/qr"

	"github.com/charmbracelet/x/term"
	"github.com/spf13/cobra"
)

func newPair(deps Dependencies) *cobra.Command {
	var pageURL, browserName string
	command := &cobra.Command{
		Use:   "pair",
		Short: "invite an app to connect to Albedo on this computer",
		Long: `Create a one-time invitation link that lets one app use Albedo on this computer.
The link expires after five minutes. Anyone using the paired app can read your
sessions and files and run commands here as your user, so open it only on a device
you trust. Creating an invitation also turns pairing back on after albedo pair disable.

The link opens Albedo's web client at https://app.albedo.sh. Run albedo pair config
to use a copy of the web client at another address, or pass --url for one invitation.`,
		Args: cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			return runPairInvite(cmd, deps, pageURL, browserName)
		},
	}
	command.Flags().StringVar(&pageURL, "url", "", "web address this invitation opens, in place of the saved one")
	command.Flags().StringVar(&browserName, "name", "", "name to show for the app in albedo pair list")
	command.AddCommand(newPairList(deps), newPairConfig(deps), newPairRename(deps), newPairRevoke(deps), newPairDisable(deps))
	return command
}

func runPairInvite(cmd *cobra.Command, deps Dependencies, pageURL, browserName string) error {
	// The daemon checks the address before it replaces the open
	// invitation. Refuse here only what no daemon would accept.
	var override *protocol.IrohWebURL
	if cmd.Flags().Changed("url") {
		if _, err := invitationPage(pageURL); err != nil {
			return err
		}
		override = &pageURL
	}
	conn, err := deps.Application.Connect(cmd.Context())
	if err != nil {
		return err
	}
	// A blank name is left out, as the web form does, so the daemon
	// names the app itself.
	var grantName *string
	if name := strings.TrimSpace(browserName); name != "" {
		grantName = &name
	}
	invite, err := daemon.InviteBrowser(cmd.Context(), conn, grantName, override)
	if err != nil {
		return err
	}
	link, err := PairingLink(invite)
	if err != nil {
		return err
	}
	return printPairInvitation(cmd, invite, link)
}

func printPairInvitation(cmd *cobra.Command, invite protocol.IrohInvitation, link string) error {
	if _, writeErr := fmt.Fprintln(cmd.OutOrStdout(), link); writeErr != nil {
		return writeErr
	}
	name := "this computer"
	if invite.Name != nil {
		name = *invite.Name
	}
	stderr := cmd.ErrOrStderr()
	_, _ = fmt.Fprintf(stderr, "\npairing invitation for %s\n", name)
	// Grouped in fours, as the web client shows it, to compare by eye.
	// PairingLink validated all 64 characters of the endpoint ID.
	id := invite.EndpointID
	_, _ = fmt.Fprintf(stderr, "  computer ID  %.4s %.4s %.4s\n", id, id[4:], id[8:])
	// 0 is no expiry: the daemon's clock gave a time the invitation
	// cannot hold.
	if invite.ExpiresAt > 0 {
		_, _ = fmt.Fprintf(stderr, "  expires      %s\n", time.Unix(invite.ExpiresAt, 0).Local().Format("15:04 MST"))
	}
	_, _ = fmt.Fprintln(stderr)
	// Someone reading the link from a file or a pipe has no use for
	// a code drawn on the terminal, so draw it only when both
	// streams are terminals.
	code := ""
	if writesToTerminal(cmd.OutOrStdout()) {
		code = terminalQR(stderr, link)
	}
	if code != "" {
		_, _ = fmt.Fprint(stderr, code)
		_, _ = fmt.Fprintln(stderr, "\nOpen the link in the app you want to pair, or scan the code with your phone.")
	} else {
		_, _ = fmt.Fprintln(stderr, "Open the link in the app you want to pair.")
	}
	_, _ = fmt.Fprintln(stderr, "Anyone with the link can pair, so keep it private.")
	_, _ = fmt.Fprintln(stderr, "Check that the app shows the same computer ID before you pair.")
	return nil
}

func newPairConfig(deps Dependencies) *cobra.Command {
	var webURL, relay string
	command := &cobra.Command{
		Use:   "config",
		Short: "show or change where invitation links open and which relay paired apps use",
		Long: `Invitation links open Albedo's web client, and paired apps reach this computer
through a relay. This shows which web client and relay are in use. They only
need changing if you host your own: pass --url or --relay to save a different
one.

Unless you choose one or set ALBEDO_IROH_RELAY, the daemon picks the closest of
n0's public relays when an invitation first turns pairing on with no app paired,
and keeps it. If it cannot measure them, it keeps n0's US East relay. Either
way the relay shows as automatic. n0 runs and rate-limits these public relays,
so save your own relay if you need more.

The word default clears the saved value. The web client goes back to the
built-in one. The relay goes back to the daemon's ALBEDO_IROH_RELAY setting if
it has one. Otherwise the daemon measures the public relays again and picks
the closest.

A new relay disconnects paired apps. Each one needs a new invitation.`,
		Args: cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			return runPairConfig(cmd, deps, webURL, relay)
		},
	}
	command.Flags().StringVar(&webURL, "url", "", "address of the web client that invitation links open")
	command.Flags().StringVar(&relay, "relay", "", "HTTPS origin of the relay paired apps connect through")
	return command
}

func runPairConfig(cmd *cobra.Command, deps Dependencies, webURL, relay string) error {
	var change protocol.IrohAddressPatch
	changedURL := cmd.Flags().Changed("url")
	changedRelay := cmd.Flags().Changed("relay")
	if changedURL {
		change.WebURL = addressChange[protocol.IrohWebURL](webURL)
	}
	if changedRelay {
		change.Relay = addressChange[protocol.IrohRelay](relay)
	}
	conn, err := deps.Application.Connect(cmd.Context())
	if err != nil {
		return err
	}
	listing, etag, err := daemon.ListPairedBrowsers(cmd.Context(), conn)
	if err != nil {
		return err
	}
	now := listing
	if changedURL || changedRelay {
		if _, err = daemon.ConfigurePairing(cmd.Context(), conn, etag, change); err != nil {
			return err
		}
		// Only the listing says whether the next invitation measures.
		if now, _, err = daemon.ListPairedBrowsers(cmd.Context(), conn); err != nil {
			return err
		}
	}
	if _, err = fmt.Fprintf(cmd.OutOrStdout(), "invitation links open at  %s\npaired apps connect via   %s\n", now.WebURL, relayLine(relayInUse(now))); err != nil {
		return err
	}
	if now.Relay != listing.Relay {
		_, _ = fmt.Fprintln(cmd.ErrOrStderr(), "Apps paired through another relay can no longer connect. Run albedo pair to invite them again.")
	}
	return nil
}

// relayOrigin is where the relay pair config names came from, printed after
// it. An automatic relay may be the closest one or the built-in relay the
// daemon kept when it could not measure, so it says no more than automatic.
type relayOrigin string

const (
	originSaved       relayOrigin = "saved"
	originEnvironment relayOrigin = "from ALBEDO_IROH_RELAY"
	originAutomatic   relayOrigin = "automatic"
	originBuiltIn     relayOrigin = "built-in"
	// originPending: the next invitation measures, so there is no relay yet.
	originPending relayOrigin = "chosen when you pair"
)

// relayInUse is the relay the next invitation uses and where it came from.
// The relay is empty when the daemon says that invitation measures first.
func relayInUse(listing protocol.IrohBrowsers) (string, relayOrigin) {
	if listing.MeasuresRelay {
		return "", originPending
	}
	switch listing.RelaySource {
	case "environment":
		return listing.Relay, originEnvironment
	case "automatic":
		return listing.Relay, originAutomatic
	case "unchosen":
		return listing.Relay, originBuiltIn
	}
	return listing.Relay, originSaved
}

// relayLine is how pair config prints a relay and its origin.
func relayLine(relay string, origin relayOrigin) string {
	if relay == "" {
		relay = "closest public relay"
	}
	return relay + " (" + string(origin) + ")"
}

// addressChange is the patch field for one address flag. The word default
// clears the saved value.
func addressChange[T ~string](value string) protocol.NullablePatchField[T] {
	if value == "default" {
		return protocol.ClearPatch[T]()
	}
	return protocol.SetNullablePatch(T(value))
}

// PairingLink is the invitation link for invite: its web address with the
// invitation in the fragment.
func PairingLink(invite protocol.IrohInvitation) (string, error) {
	page, err := invitationPage(invite.WebURL)
	if err != nil {
		return "", err
	}
	return invitationLink(*page, invite)
}

func invitationLink(page url.URL, invite protocol.IrohInvitation) (string, error) {
	invitation, err := encodeInvitation(invite)
	if err != nil {
		return "", err
	}
	page.Fragment = "pair=" + invitation
	return page.String(), nil
}

// invitationVersion is the first byte of every invitation.
const invitationVersion = 2

// invitationChars is the longest invitation the browser binding reads
// (MAX_INVITATION in native/iroh/src/pairing.rs).
const invitationChars = 4096

// invitationFieldError names the field of an invitation that cannot be written.
type invitationFieldError string

func (field invitationFieldError) Error() string {
	switch field {
	case "endpoint_id":
		return "the daemon returned a computer ID that is not 64 lower-case hex digits"
	case "code":
		return "the daemon returned an invitation code that is not 32 bytes in base64url"
	case "relay":
		return "the relay address is too long for an invitation"
	case "name":
		return "the computer name is longer than 32 bytes"
	default:
		return "the invitation expiry does not fit 32 bits"
	}
}

// encodeInvitation writes the invitation in a #pair= link: base64url without
// padding of the version byte, the 32 bytes of the endpoint id, the 32 bytes
// of the code, the expiry as 4 big-endian bytes (0 for none), the relay after
// its 2-byte big-endian length, and the name after its 1-byte length (0 for
// none). An invitation longer than the reader's invitationChars is refused. The browser binding reads it (native/iroh/src/pairing.rs), and the
// settings screen writes the same bytes (web/src/lib/pairing/invitation.ts).
func encodeInvitation(invite protocol.IrohInvitation) (string, error) {
	if !hexID(invite.EndpointID) {
		return "", invitationFieldError("endpoint_id")
	}
	endpoint, _ := hex.DecodeString(invite.EndpointID)
	// The decoder skips line breaks, so only a code that encodes back to the
	// same text is the daemon's spelling of its 32 bytes.
	code, err := base64.RawURLEncoding.Strict().DecodeString(invite.Code)
	if err != nil || len(code) != 32 || base64.RawURLEncoding.EncodeToString(code) != invite.Code {
		return "", invitationFieldError("code")
	}
	relay := invite.Relay
	relayBytes := len(relay)
	if relayBytes > math.MaxUint16 {
		return "", invitationFieldError("relay")
	}
	var name string
	if invite.Name != nil {
		name = *invite.Name
	}
	nameBytes := len(name)
	if nameBytes > 32 {
		return "", invitationFieldError("name")
	}
	if invite.ExpiresAt < 0 || invite.ExpiresAt > math.MaxUint32 {
		return "", invitationFieldError("expires_at")
	}
	payload := make([]byte, 0, 1+32+32+4+2+len(relay)+1+len(name))
	payload = append(payload, invitationVersion)
	payload = append(payload, endpoint...)
	payload = append(payload, code...)
	payload = binary.BigEndian.AppendUint32(payload, uint32(invite.ExpiresAt))
	payload = binary.BigEndian.AppendUint16(payload, uint16(relayBytes))
	payload = append(payload, relay...)
	payload = append(payload, byte(nameBytes))
	payload = append(payload, name...)
	// The relay is the only field long enough to pass the reader's limit.
	if base64.RawURLEncoding.EncodedLen(len(payload)) > invitationChars {
		return "", invitationFieldError("relay")
	}
	return base64.RawURLEncoding.EncodeToString(payload), nil
}

// invitationPage reads a web address as a link base. Whether the address is
// one an invitation may open is the daemon's decision; this refuses only what
// cannot be a link base at all.
func invitationPage(value string) (*url.URL, error) {
	page, err := url.Parse(value)
	if err != nil || page.Hostname() == "" || page.User != nil || page.Fragment != "" {
		return nil, errors.New("the Albedo web address must be a full URL without a user name, password, or #fragment")
	}
	if text := page.Port(); text != "" {
		if port, err := strconv.Atoi(text); err != nil || port < 1 || port > 65535 {
			return nil, fmt.Errorf("the Albedo web address has port %s; use a port from 1 to 65535", text)
		}
	}
	return page, nil
}

func newPairList(deps Dependencies) *cobra.Command {
	command := &cobra.Command{
		Use:   "list",
		Short: "list apps paired with this computer",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			conn, err := deps.Application.Connect(cmd.Context())
			if err != nil {
				return err
			}
			listing, _, err := daemon.ListPairedBrowsers(cmd.Context(), conn)
			if err != nil {
				return err
			}
			return writePairList(cmd.OutOrStdout(), listing)
		},
	}
	return command
}

// writePairList prints the paired apps, then whether pairing is off, which
// holds whether or not any app is paired.
func writePairList(out io.Writer, listing protocol.IrohBrowsers) error {
	if len(listing.Browsers) == 0 {
		if _, err := fmt.Fprintln(out, "No apps are paired with this computer yet. Run albedo pair to invite one."); err != nil {
			return err
		}
	}
	for _, browser := range listing.Browsers {
		stamp := func(seconds int64) string { return time.Unix(seconds, 0).Local().Format("Jan 2 15:04") }
		if _, err := fmt.Fprintf(out, "%s\n  id              %s\n  paired          %s\n  last connected  %s\n",
			browser.Name, browser.ID, stamp(browser.PairedAt), stamp(browser.LastConnectedAt)); err != nil {
			return err
		}
	}
	if !listing.Enabled {
		_, err := fmt.Fprintln(out, "\nPairing is off. Run albedo pair to turn it back on.")
		return err
	}
	return nil
}

func newPairRename(deps Dependencies) *cobra.Command {
	return &cobra.Command{
		Use:   "rename <id> <name>",
		Short: "rename a pairing",
		Args:  cobra.ExactArgs(2),
		RunE: func(cmd *cobra.Command, args []string) error {
			if err := checkPairingID(args[0]); err != nil {
				return err
			}
			conn, err := deps.Application.Connect(cmd.Context())
			if err != nil {
				return err
			}
			if err = daemon.RenameBrowser(cmd.Context(), conn, args[0], args[1]); err != nil {
				return err
			}
			_, err = fmt.Fprintf(cmd.OutOrStdout(), "Renamed pairing %s to %q.\n", args[0], args[1])
			return err
		},
	}
}

func newPairRevoke(deps Dependencies) *cobra.Command {
	return &cobra.Command{
		Use:   "revoke <id>",
		Short: "remove a pairing so the app can no longer connect",
		Long:  "Disconnect the app and remove its pairing. Work it already started keeps running. The app needs a new invitation to connect again.",
		Args:  cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			if err := checkPairingID(args[0]); err != nil {
				return err
			}
			conn, err := deps.Application.Connect(cmd.Context())
			if err != nil {
				return err
			}
			if err = daemon.RevokeBrowser(cmd.Context(), conn, args[0]); err != nil {
				return err
			}
			_, err = fmt.Fprintf(cmd.OutOrStdout(), "Removed pairing %s. It needs a new invitation to connect again.\n", args[0])
			return err
		},
	}
}

// checkPairingID accepts only a full pairing id from albedo pair list. The id
// becomes a path segment, so anything else could name another operation.
func checkPairingID(id string) error {
	if !hexID(id) {
		return fmt.Errorf("%q is not a pairing id; copy the full id from albedo pair list", id)
	}
	return nil
}

// hexID reports whether id is 64 lowercase hex characters, the form of a
// pairing id and of an iroh endpoint id.
func hexID(id string) bool {
	return len(id) == 64 && strings.Trim(id, "0123456789abcdef") == ""
}

// errPairDisableNoDaemon is pair disable finding no running daemon to turn
// pairing off in.
var errPairDisableNoDaemon = errors.New("the daemon is stopped, and paired apps may connect again when it starts. Start it with albedo daemon, then run albedo pair disable again")

func newPairDisable(deps Dependencies) *cobra.Command {
	return &cobra.Command{
		Use:   "disable",
		Short: "turn pairing off for every paired app",
		Long:  "Turn pairing off: disconnect every paired app and cancel the open invitation. Paired apps stay on the list. Run albedo pair to create an invitation and turn pairing back on for all of them.",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			conn, err := deps.Application.Existing(cmd.Context())
			if err != nil {
				return err
			}
			if conn == nil {
				return errPairDisableNoDaemon
			}
			if err = daemon.CheckAPI(conn); err != nil {
				return err
			}
			if err = daemon.DisablePairing(cmd.Context(), conn); err != nil {
				return err
			}
			_, err = fmt.Fprintln(cmd.OutOrStdout(), "Pairing is off. Paired apps stay on the list; run albedo pair to turn it back on.")
			return err
		},
	}
}

// isTerminal reports whether output writes to a terminal, by asking for its
// window size. Tests replace it.
var isTerminal = func(output io.Writer) bool {
	file, isFile := output.(*os.File)
	if !isFile {
		return false
	}
	_, _, err := term.GetSize(file.Fd())
	return err == nil
}

// writesToTerminal is isTerminal of the stream behind a command's writer.
func writesToTerminal(output io.Writer) bool {
	if writer, isChecked := output.(*checkedWriter); isChecked {
		output = writer.Writer
	}
	return isTerminal(output)
}

// terminalQR is the QR code for link when output is a terminal. A window too
// small for the code still gets it: the user can make the window larger and
// scroll back, and cannot ask for a code that was left out.
func terminalQR(output io.Writer, link string) string {
	if !writesToTerminal(output) {
		return ""
	}
	code, err := qr.Encode(link)
	if err != nil {
		return ""
	}
	return code.Render()
}
