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
func (c *Core) setWebThreadTheme(threadID string, light, dark []string, emoji string) {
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
	// sampled color is the chat's theme.
	if catLight, catDark, ok := c.gradientEndingIn(light, dark); ok {
		c.setThreadTheme(threadID, catLight, catDark, emoji)
		return
	}
	// Otherwise the samples are what the web app rendered in each appearance.
	c.setThreadTheme(threadID, light, dark, emoji)
}

// gradientEndingIn finds a cached catalog gradient whose last stop is the single color the web
// app showed (in the light variant, or else in the dark one).
func (c *Core) gradientEndingIn(light, dark []string) (catLight, catDark []string, ok bool) {
	if len(light) != 1 && len(dark) != 1 {
		return nil, nil, false
	}
	matches := func(stops, sample []string) bool {
		return len(stops) >= 2 && len(sample) == 1 && stops[len(stops)-1] == sample[0]
	}
	for _, value := range c.store.ValuesWithPrefix(kvThemeColors) {
		if value == "default" {
			continue
		}
		cl, cd := splitColorsKV(value)
		if len(cd) == 0 {
			cd = cl
		}
		if matches(cl, light) || matches(cd, dark) {
			return cl, cd, true
		}
	}
	return nil, nil, false
}

// themeColors returns catalog colors as "#rrggbb" for the light and the dark variant: one for
// a solid theme, several for a gradient (top first), or none for the default theme. The dark
// variant is empty when the theme doesn't have one.
func (c *Core) themeColors(ctx context.Context, themeID int64) (light, dark []string, err error) {
	if themeID == 0 {
		return nil, nil, nil
	}
	cacheKey := kvThemeColors + id64(themeID)
	if cached := c.store.Get(cacheKey); cached != "" {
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
				FallbackColor     string   `json:"fallback_color"`
				GradientColors    []string `json:"gradient_colors"`
				ComposerTintColor *string  `json:"composer_tint_color"`
				AlternativeThemes []struct {
					AppColorMode   string   `json:"app_color_mode"`
					FallbackColor  string   `json:"fallback_color"`
					GradientColors []string `json:"gradient_colors"`
				} `json:"alternative_themes"`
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
	for _, value := range theme.GradientColors {
		if color, ok := argbToHex(value); ok {
			light = append(light, color)
		}
	}
	for _, alt := range theme.AlternativeThemes {
		if alt.AppColorMode != "DARK" {
			continue
		}
		for _, value := range alt.GradientColors {
			if color, ok := argbToHex(value); ok {
				dark = append(dark, color)
			}
		}
		if len(dark) == 0 {
			if color, ok := argbToHex(alt.FallbackColor); ok {
				dark = []string{color}
			}
		}
		break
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
	c.store.Set(cacheKey, joinColorsKV(light, dark))
	return light, dark, nil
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
// reaction emoji (empty: Messenger's default theme / like).
func (c *Core) setThreadTheme(threadID string, light, dark []string, emoji string) {
	for _, color := range append(append([]string{}, light...), dark...) {
		if !hexColorPattern.MatchString(color) {
			c.log.Warn().Str("thread_id", threadID).Strs("colors", light).Msg("Ignoring invalid bubble colors")
			return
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
