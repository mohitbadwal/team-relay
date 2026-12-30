package receiver

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"time"
)

// clicker is the desktop app, or someone who claims to be it.
type clicker struct {
	*testing.T
	control *ControlServer
	key     ed25519.PrivateKey
	count   int
}

func newClicker(t *testing.T, control *ControlServer) *clicker {
	t.Helper()
	_, key, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	return &clicker{T: t, control: control, key: key}
}

func (c *clicker) sign(at time.Time, action ...string) SignedClick {
	c.Helper()
	c.count++
	text, err := json.Marshal(Click{ID: strconv.Itoa(c.count), At: at.Unix(), Action: action, Answer: "typed by hand"})
	if err != nil {
		c.Fatal(err)
	}
	return SignedClick{Click: string(text), Signature: ed25519.Sign(c.key, text), Key: c.key.Public().(ed25519.PublicKey)}
}

func (c *clicker) send(signed SignedClick, token string) *httptest.ResponseRecorder {
	c.Helper()
	body, err := json.Marshal(signed)
	if err != nil {
		c.Fatal(err)
	}
	request := httptest.NewRequest(http.MethodPost, "/v1/click", bytes.NewReader(body))
	request.Header.Set("Authorization", "Bearer "+token)
	response := httptest.NewRecorder()
	c.control.server.Handler.ServeHTTP(response, request)
	return response
}

func (c *clicker) click(want int, action ...string) string {
	c.Helper()
	response := c.send(c.sign(time.Now(), action...), "local-secret")
	if response.Code != want {
		c.Fatalf("%v = %d %s, want %d", action, response.Code, response.Body, want)
	}
	return response.Body.String()
}

func TestThePersonDecidesWhileAnAgentRuns(t *testing.T) {
	controller := &fakeApprovalController{}
	control, err := NewControlServer("127.0.0.1:8787", "local-secret", controller)
	if err != nil {
		t.Fatal(err)
	}
	app := newClicker(t, control)
	if body := app.click(http.StatusOK, "pending"); !strings.Contains(body, `"busy":false`) {
		t.Fatalf("pending = %s", body)
	}
	controller.busy = true
	if body := app.click(http.StatusOK, "pending"); !strings.Contains(body, `"busy":true`) {
		t.Fatalf("pending = %s", body)
	}
	app.click(http.StatusOK, "inspect", "req_1")
	app.click(http.StatusAccepted, "approve", "req_2", "teammate_always")
	app.click(http.StatusOK, "deny", "req_3")
	app.click(http.StatusAccepted, "reply", "req_4")
	app.click(http.StatusOK, "approval-grants")
	app.click(http.StatusOK, "revoke-approval-grant", "grant_1")
	app.click(http.StatusOK, "activity-read", "req_5")
	if controller.inspected != "req_1" || controller.approved != "req_2" || controller.level != ApprovalLevelTeammateAlways || controller.denied != "req_3" ||
		controller.reply != "typed by hand" || controller.revoked != "grant_1" || len(controller.read) != 1 {
		t.Fatalf("decisions = %+v", controller)
	}
	app.click(http.StatusOK, "pause", "60")
	if !controller.paused {
		t.Fatal("not paused")
	}
	app.click(http.StatusOK, "resume")
	if controller.paused {
		t.Fatal("still paused")
	}
	app.click(http.StatusBadRequest, "restart")
}

// The agent has the same user, so it knows the control token and everything on
// disk, but not the key of the app.
func TestARunningAgentCannotDecide(t *testing.T) {
	controller := &fakeApprovalController{}
	control, err := NewControlServer("127.0.0.1:8787", "local-secret", controller)
	if err != nil {
		t.Fatal(err)
	}
	app, agent := newClicker(t, control), newClicker(t, control)
	seen := app.sign(time.Now(), "approve", "req_1", "ask_always")
	if response := app.send(seen, "local-secret"); response.Code != http.StatusAccepted {
		t.Fatalf("first click = %d", response.Code)
	}
	controller.busy, controller.approved = true, ""

	own := agent.sign(time.Now(), "approve", "req_2", "all_always")
	borrowed := own
	borrowed.Key = seen.Key
	changed := app.sign(time.Now(), "approve", "req_1", "ask_always")
	changed.Click = strings.Replace(changed.Click, "req_1", "req_2", 1)
	for name, attempt := range map[string]struct {
		click SignedClick
		want  int
	}{
		"its own key":            {own, http.StatusLocked},
		"the app's key":          {borrowed, http.StatusForbidden},
		"another request":        {changed, http.StatusForbidden},
		"the same click again":   {seen, http.StatusForbidden},
		"an old click":           {app.sign(time.Now().Add(-2*maxClickAge), "approve", "req_2", "ask_always"), http.StatusForbidden},
		"a click from tomorrow":  {app.sign(time.Now().Add(24*time.Hour), "approve", "req_2", "ask_always"), http.StatusForbidden},
		"no signature":           {SignedClick{Click: own.Click}, http.StatusForbidden},
		"a signature of nothing": {SignedClick{Click: "{}", Key: own.Key, Signature: ed25519.Sign(agent.key, []byte("{}"))}, http.StatusForbidden},
	} {
		if response := agent.send(attempt.click, "local-secret"); response.Code != attempt.want {
			t.Errorf("%s = %d %s, want %d", name, response.Code, response.Body, attempt.want)
		}
	}
	if response := app.send(app.sign(time.Now(), "approve", "req_2", "ask_always"), "wrong"); response.Code != http.StatusUnauthorized {
		t.Errorf("without the control token = %d", response.Code)
	}
	if controller.approved != "" {
		t.Fatalf("the agent approved %q", controller.approved)
	}
	app.click(http.StatusAccepted, "approve", "req_2", "ask_always") // It did not lock the app out.
}

func TestAnAppOpenedDuringARunWaitsForItsEnd(t *testing.T) {
	controller := &fakeApprovalController{busy: true}
	control, err := NewControlServer("127.0.0.1:8787", "local-secret", controller)
	if err != nil {
		t.Fatal(err)
	}
	app := newClicker(t, control)
	app.click(http.StatusLocked, "approve", "req_1", "ask_always")
	controller.busy = false
	app.click(http.StatusOK, "pending")
	controller.busy = true
	app.click(http.StatusAccepted, "approve", "req_1", "ask_always")
	reopened := newClicker(t, control)
	reopened.click(http.StatusLocked, "pending")
	app.click(http.StatusOK, "pending")
}

func (r *parallelReceiver) allow(requestID string, level ApprovalLevel) {
	r.Helper()
	if _, err := r.service.Approve(person(), requestID, level); err != nil {
		r.Fatalf("the person could not allow %s: %v", requestID, err)
	}
}

func person() context.Context { return context.WithValue(context.Background(), personKey{}, true) }
