package libhermes

import "encoding/json"

type responseEnvelope struct {
	Type   string `json:"type"`
	ID     int64  `json:"id"`
	Result any    `json:"result,omitempty"`
	Error  string `json:"error,omitempty"`
}

type eventEnvelope struct {
	Type  string `json:"type"`
	Event string `json:"event"`
	Data  any    `json:"data"`
}

func (c *Core) emitResponse(id int64, result any, err error) {
	env := responseEnvelope{Type: "response", ID: id}
	if err != nil {
		env.Error = err.Error()
	} else if result == nil {
		env.Result = struct{}{}
	} else {
		env.Result = result
	}
	c.emitJSON(env)
}

func (c *Core) emitEvent(name string, data any) {
	c.emitJSON(eventEnvelope{Type: "event", Event: name, Data: data})
}

func (c *Core) emitJSON(value any) {
	data, err := json.Marshal(value)
	if err != nil {
		c.log.Err(err).Msg("Failed to encode library output")
		return
	}
	c.emitLock.Lock()
	defer c.emitLock.Unlock()
	if c.output != nil {
		c.output(data)
	}
}
