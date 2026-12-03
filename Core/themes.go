package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"strings"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/graphql"
	"go.mau.fi/mautrix-meta/pkg/messagix/socket"
)

// The web app's query for a theme's colors (by theme ID). Doc IDs change when Meta redeploys
// the web app; then this needs the new one (see WebDOMInspector's WebNetLog mode).
const themeQueryName = "MWPThreadThemeProviderQuery"

func init() {
	graphql.GraphQLDocs[themeQueryName] = graphql.GraphQLDoc{DocID: "27838938182397954", FriendlyName: themeQueryName}
}

// refreshTheme asks for the chat's row, as the web app does when it opens one. The row arrives
// through the sync shortly after, with the theme ID and quick reaction emoji (see noteTheme).
//
// Not for encrypted chats: their row is the unencrypted chat they replaced, with its old theme,
// and a theme changed while the app wasn't running is never sent to us. The app reads their
// theme from the web app instead; changes while running arrive as LSUpdateThreadTheme.
func (c *Core) refreshTheme(ctx context.Context, threadID string) error {
	if t := c.store.GetThread(threadID); t != nil && t.Type.IsWhatsApp() {
		return nil
	}
	cli, err := waitForConnection(ctx, c, c.requireClient)
	if err != nil {
		return err
	}
	if err := cli.WaitUntilCanSendMessages(ctx, 30*time.Second); err != nil {
		return err
	}
	key := c.fbThreadKey(threadID)
	resp, err := cli.ExecuteTasks(ctx, &socket.CreateThreadTask{ThreadFBID: key, SyncGroup: syncGroupMain})
	if err != nil {
		return err
	}
	c.handleTable(resp)
	return nil
}

// noteTheme stores a chat's theme from its thread row, fetching the theme's colors if they
// aren't cached yet. A gradient's real stops exist only in the theme catalog: the web app
// renders gradient themes as solid interpolated colors, so a web read (setWebThreadTheme)
// can't see them and a catalog gradient always overwrites what it sampled.
func (c *Core) noteTheme(threadID string, themeID int64, emoji string) {
	if themeID != 0 {
		c.store.Set(kvThemeID+threadID, id64(themeID))
	} else {
		c.store.Delete(kvThemeID + threadID)
	}
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
		defer cancel()
		light, dark, err := c.themeColors(ctx, themeID)
		if err != nil {
			c.log.Warn().Err(err).Str("thread_id", threadID).Int64("theme", themeID).Msg("Couldn't get the theme's colors")
			return
		}
		if len(light) >= 2 {
			c.log.Debug().Str("thread_id", threadID).Int64("theme", themeID).Strs("colors", light).Strs("dark", dark).Str("emoji", emoji).Msg("Thread theme")
			c.setThreadTheme(threadID, light, dark, emoji)
			return
		}
		// The default theme ("Classic"): no custom colors, so whatever a web read sampled for
		// it goes (the app renders Messenger's default blue), and the chat's theme isn't
		// web-authoritative anymore.
		if len(light) == 0 {
			c.store.Delete(kvWebTheme + threadID)
			c.setThreadTheme(threadID, nil, nil, emoji)
			return
		}
		// A solid theme's color the web app already read is authoritative (the catalog's can
		// differ from what the client displays).
		if c.store.Get(kvWebTheme+threadID) != "" {
			return
		}
		c.log.Debug().Str("thread_id", threadID).Int64("theme", themeID).Strs("colors", light).Strs("dark", dark).Str("emoji", emoji).Msg("Thread theme")
		c.setThreadTheme(threadID, light, dark, emoji)
	}()
}

// setWebThreadTheme makes the web app's rendered colors authoritative for this chat (light and
// dark variants, each read in its own appearance). Meta's theme query can return a different
// color than the one the Messenger client actually displays. Gradient themes are the
// exception: the web app paints them as solid interpolated colors, so its DOM can only be
// sampled wrongly — the catalog's gradient stops win whenever the chat's theme is a gradient
// there. The default theme is the other exception: the web app renders it as a solid blue,
// and the app shows its own default blue instead.
//
// `incoming` is the web app's incoming bubble and text colors, kept for a chat with custom
// colors that no catalog theme is known for (the catalog's are fuller: with the background).
func (c *Core) setWebThreadTheme(threadID string, light, dark []string, emoji string, incoming apiTheme) {
	c.store.Set(kvWebTheme+threadID, "1")
	if id := c.store.Get(kvThemeID + threadID); id != "" {
		if themeID, err := strconv.ParseInt(id, 10, 64); err == nil {
			ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
			defer cancel()
			if catLight, catDark, err := c.themeColors(ctx, themeID); err == nil {
				if len(catLight) >= 2 {
					c.setThreadTheme(threadID, catLight, catDark, emoji)
					return
				}
				if catLight == nil {
					c.setThreadTheme(threadID, nil, nil, emoji)
					return
				}
			}
		}
	}
	// No catalog answer (the encrypted chats the rows don't cover). The web app paints these
	// chats' bubbles flat, in the gradient's last stop: a known catalog gradient ending in the
	// sampled color is the chat's theme (with its background and incoming colors).
	if themeID, catLight, catDark, ok := c.gradientEndingIn(light, dark); ok {
		extrasChanged := c.setOrDelete(kvMatchedTheme+threadID, themeID)
		extrasChanged = c.setOrDelete(kvWebExtras+threadID, "") || extrasChanged
		if !c.setThreadTheme(threadID, catLight, catDark, emoji) && extrasChanged {
			c.emitThread(threadID)
		}
		return
	}
	// Otherwise the samples are what the web app rendered in each appearance, with its
	// incoming colors when the chat has a custom theme (the default's are the app's own gray).
	for _, variant := range []*apiThemeVariant{&incoming.Light, &incoming.Dark} {
		if len(variant.IncomingColors) > 0 && !hexColorPattern.MatchString(variant.IncomingColors[0]) {
			variant.IncomingColors = nil
		}
		if !hexColorPattern.MatchString(variant.IncomingTextColor) {
			variant.IncomingTextColor = ""
		}
	}
	webExtras := ""
	if len(light) > 0 || len(dark) > 0 {
		if len(incoming.Light.IncomingColors) > 0 || len(incoming.Dark.IncomingColors) > 0 {
			if data, err := json.Marshal(incoming); err == nil {
				webExtras = string(data)
			}
		}
	}
	extrasChanged := c.setOrDelete(kvMatchedTheme+threadID, "")
	extrasChanged = c.setOrDelete(kvWebExtras+threadID, webExtras) || extrasChanged
	if !c.setThreadTheme(threadID, light, dark, emoji) && extrasChanged {
		c.emitThread(threadID)
	}
}

// nonEmpty is a one-color list, or nil for "".
func nonEmpty(color string) []string {
	if color == "" {
		return nil
	}
	return []string{color}
}

// gradientEndingIn finds a cached catalog gradient whose last stop is the single color the web
// app showed (in the light variant, or else in the dark one), and its theme ID.
func (c *Core) gradientEndingIn(light, dark []string) (themeID string, catLight, catDark []string, ok bool) {
	if len(light) != 1 && len(dark) != 1 {
		return "", nil, nil, false
	}
	matches := func(stops, sample []string) bool {
		return len(stops) >= 2 && len(sample) == 1 && stops[len(stops)-1] == sample[0]
	}
	for _, kv := range c.store.KVWithPrefix(kvThemeColors) {
		if kv[1] == "default" {
			continue
		}
		cl, cd := splitColorsKV(kv[1])
		if len(cd) == 0 {
			cd = cl
		}
		if matches(cl, light) || matches(cd, dark) {
			return strings.TrimPrefix(kv[0], kvThemeColors), cl, cd, true
		}
	}
	return "", nil, nil, false
}

// themeColors returns catalog colors as "#rrggbb" for the light and the dark variant: one for
// a solid theme, several for a gradient (top first), or none for the default theme. The dark
// variant is empty when the theme doesn't have one.
func (c *Core) themeColors(ctx context.Context, themeID int64) (light, dark []string, err error) {
	if themeID == 0 {
		return nil, nil, nil
	}
	cacheKey := kvThemeColors + id64(themeID)
	// Themes cached before backgrounds were kept have no extras yet: fetched again.
	if cached := c.store.Get(cacheKey); cached == "default" || (cached != "" && c.store.Get(kvThemeExtras+id64(themeID)) != "") {
		if cached == "default" {
			return nil, nil, nil
		}
		light, dark = splitColorsKV(cached)
		if len(dark) == 0 {
			dark = light
		}
		return light, dark, nil
	}
	cli, err := c.requireClient()
	if err != nil {
		return nil, nil, err
	}
	_, body, err := cli.GetHTTP().MakeGraphQLRequest(ctx, themeQueryName, map[string]string{"id": id64(themeID)})
	if err != nil {
		return nil, nil, err
	}
	var parsed struct {
		Data struct {
			Theme *struct {
				catalogVariant
				AlternativeThemes []catalogVariant `json:"alternative_themes"`
			} `json:"messenger_thread_theme"`
		} `json:"data"`
	}
	if err := json.Unmarshal(body, &parsed); err != nil {
		return nil, nil, fmt.Errorf("theme %d: %w", themeID, err)
	}
	theme := parsed.Data.Theme
	if theme == nil {
		return nil, nil, fmt.Errorf("theme %d not in the response: %.200s", themeID, body)
	}
	light = hexColors(theme.GradientColors)
	darkVariant := &theme.catalogVariant
	for i := range theme.AlternativeThemes {
		if theme.AlternativeThemes[i].AppColorMode == "DARK" {
			darkVariant = &theme.AlternativeThemes[i]
			dark = hexColors(darkVariant.GradientColors)
			if len(dark) == 0 {
				if color, ok := argbToHex(darkVariant.FallbackColor); ok {
					dark = []string{color}
				}
			}
			break
		}
	}
	// "Classic" (the plain default theme) is all nulls with the default blue as its fallback:
	// the chat has no custom colors, and the app renders Messenger's default blue.
	if len(light) == 0 && theme.ComposerTintColor == nil && theme.FallbackColor == "FF0099FF" {
		c.store.Set(cacheKey, "default")
		return nil, nil, nil
	}
	if len(light) < 2 {
		light = nil
		if color, ok := argbToHex(theme.FallbackColor); ok {
			light = []string{color}
		}
	}
	if len(light) == 0 {
		return nil, nil, errors.New("theme has no colors")
	}
	if len(dark) == 0 {
		dark = light
	}
	extras := apiTheme{Light: theme.catalogVariant.extras(), Dark: darkVariant.extras()}
	if data, err := json.Marshal(extras); err == nil {
		c.store.Set(kvThemeExtras+id64(themeID), string(data))
	}
	c.store.Set(cacheKey, joinColorsKV(light, dark))
	// The chats with this theme get its background and incoming colors now.
	c.emitThreadsWithTheme(id64(themeID))
	return light, dark, nil
}

// catalogVariant is one appearance of a theme in the catalog's response (the theme itself is
// the light one; its alternative_themes hold the dark one).
type catalogVariant struct {
	AppColorMode      string   `json:"app_color_mode"`
	FallbackColor     string   `json:"fallback_color"`
	GradientColors    []string `json:"gradient_colors"`
	ComposerTintColor *string  `json:"composer_tint_color"`
	BackgroundAsset   *struct {
		ID    string `json:"id"`
		Image struct {
			URI string `json:"uri"`
		} `json:"image"`
	} `json:"background_asset"`
	BackgroundGradientColors     []string `json:"background_gradient_colors"`
	InboundMessageGradientColors []string `json:"inbound_message_gradient_colors"`
	InboundMessageTextColor      *string  `json:"inbound_message_text_color"`
}

// extras is what the app shows besides the outgoing bubbles: the chat's background and the
// incoming bubbles' colors.
func (v *catalogVariant) extras() apiThemeVariant {
	var extras apiThemeVariant
	if asset := v.BackgroundAsset; asset != nil && asset.ID != "" && asset.Image.URI != "" {
		extras.BackgroundID = asset.ID
		extras.BackgroundURL = asset.Image.URI
	}
	extras.BackgroundColors = hexColors(v.BackgroundGradientColors)
	extras.IncomingColors = hexColors(v.InboundMessageGradientColors)
	if v.InboundMessageTextColor != nil {
		if color, ok := argbToHex(*v.InboundMessageTextColor); ok {
			extras.IncomingTextColor = color
		}
	}
	return extras
}

// hexColors turns catalog colors ("AARRGGBB") into "#rrggbb", skipping invalid ones.
func hexColors(values []string) []string {
	var colors []string
	for _, value := range values {
		if color, ok := argbToHex(value); ok {
			colors = append(colors, color)
		}
	}
	return colors
}

// themeIDOf is the catalog theme a chat shows: from its thread row, or, for an encrypted chat
// (no rows), the theme its web colors were matched to.
func (s *Store) themeIDOf(threadID string) string {
	if id := s.Get(kvThemeID + threadID); id != "" {
		return id
	}
	return s.Get(kvMatchedTheme + threadID)
}

// emitThreadsWithTheme sends the chats that show this theme again (their extras changed).
func (c *Core) emitThreadsWithTheme(themeID string) {
	for _, prefix := range []string{kvThemeID, kvMatchedTheme} {
		for _, kv := range c.store.KVWithPrefix(prefix) {
			if kv[1] == themeID {
				c.emitThread(strings.TrimPrefix(kv[0], prefix))
			}
		}
	}
}

// refreshThemeAssets fetches a chat's theme from the catalog again: its background picture's
// link expired (Meta's CDN links are signed for a few days).
func (c *Core) refreshThemeAssets(ctx context.Context, threadID string) error {
	id := c.store.themeIDOf(threadID)
	themeID, err := strconv.ParseInt(id, 10, 64)
	if err != nil || themeID == 0 {
		return nil
	}
	c.store.Delete(kvThemeColors + id)
	c.store.Delete(kvThemeExtras + id)
	_, _, err = c.themeColors(ctx, themeID)
	return err
}

// splitColorsKV reads the stored "light,light|dark,dark" pair.
func splitColorsKV(value string) (light, dark []string) {
	lightPart, darkPart, _ := strings.Cut(value, "|")
	if lightPart != "" {
		light = strings.Split(lightPart, ",")
	}
	if darkPart != "" {
		dark = strings.Split(darkPart, ",")
	}
	return light, dark
}

// joinColorsKV writes the stored "light,light|dark,dark" pair.
func joinColorsKV(light, dark []string) string {
	value := strings.Join(light, ",")
	if len(dark) > 0 {
		value += "|" + strings.Join(dark, ",")
	}
	return value
}

// argbToHex turns Messenger's "AARRGGBB" (or "RRGGBB") into "#rrggbb".
func argbToHex(value string) (string, bool) {
	value = strings.TrimPrefix(value, "#")
	if len(value) == 8 {
		value = value[2:]
	}
	if len(value) != 6 {
		return "", false
	}
	if _, err := strconv.ParseUint(value, 16, 32); err != nil {
		return "", false
	}
	return "#" + strings.ToLower(value), true
}

var hexColorPattern = regexp.MustCompile(`^#[0-9a-f]{6}$`)

// setThreadTheme stores the chat's custom bubble colors (light and dark variants) and quick
// reaction emoji (empty: Messenger's default theme / like). Reports whether they changed (the
// chat was sent again then).
func (c *Core) setThreadTheme(threadID string, light, dark []string, emoji string) bool {
	for _, color := range append(append([]string{}, light...), dark...) {
		if !hexColorPattern.MatchString(color) {
			c.log.Warn().Str("thread_id", threadID).Strs("colors", light).Msg("Ignoring invalid bubble colors")
			return false
		}
	}
	if len(emoji) > 64 {
		c.log.Warn().Str("thread_id", threadID).Int("length", len(emoji)).Msg("Ignoring invalid quick reaction emoji")
		emoji = ""
	}
	changed := c.setOrDelete(kvColors+threadID, joinColorsKV(light, dark))
	changed = c.setOrDelete(kvEmoji+threadID, emoji) || changed
	if changed {
		c.emitThread(threadID)
	}
	return changed
}

// setOrDelete stores a kv value (deleting it when empty) and reports whether it changed.
func (c *Core) setOrDelete(key, value string) bool {
	if c.store.Get(key) == value {
		return false
	}
	if value == "" {
		c.store.Delete(key)
	} else {
		c.store.Set(key, value)
	}
	return true
}
