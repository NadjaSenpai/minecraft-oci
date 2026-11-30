package main

import (
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"math/big"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

type testIdP struct {
	key *rsa.PrivateKey
	kid string
	srv *httptest.Server
}

func newTestIdP(t *testing.T) *testIdP {
	t.Helper()
	k, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	idp := &testIdP{key: k, kid: "kid-1"}
	idp.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b64 := base64.RawURLEncoding.EncodeToString
		_ = json.NewEncoder(w).Encode(map[string]any{"keys": []map[string]string{{
			"kid": idp.kid, "kty": "RSA", "alg": "RS256",
			"n": b64(k.N.Bytes()), "e": b64(big.NewInt(int64(k.E)).Bytes()),
		}}})
	}))
	t.Cleanup(idp.srv.Close)
	return idp
}

func (p *testIdP) sign(t *testing.T, kid string, claims map[string]any) string {
	t.Helper()
	enc := func(v any) string {
		b, _ := json.Marshal(v)
		return base64.RawURLEncoding.EncodeToString(b)
	}
	head := enc(map[string]string{"alg": "RS256", "kid": kid, "typ": "JWT"})
	body := enc(claims)
	sum := sha256.Sum256([]byte(head + "." + body))
	sig, err := rsa.SignPKCS1v15(rand.Reader, p.key, crypto.SHA256, sum[:])
	if err != nil {
		t.Fatal(err)
	}
	return head + "." + body + "." + base64.RawURLEncoding.EncodeToString(sig)
}

func (p *testIdP) verifier() *accessVerifier {
	v := newAccessVerifier("myteam", "aud-123")
	v.certsURL = p.srv.URL
	return v
}

func TestAccessVerify(t *testing.T) {
	idp := newTestIdP(t)
	v := idp.verifier()
	now := time.Now().Unix()
	good := map[string]any{"aud": []string{"aud-123"}, "exp": now + 300, "iat": now,
		"iss": "https://myteam.cloudflareaccess.com", "email": "a@example.com"}

	c, err := v.verify(idp.sign(t, "kid-1", good))
	if err != nil {
		t.Fatalf("valid token rejected: %v", err)
	}
	if c.Email != "a@example.com" {
		t.Fatalf("email = %q", c.Email)
	}

	cases := map[string]func(m map[string]any){
		"expired":   func(m map[string]any) { m["exp"] = now - 3600 },
		"wrong aud": func(m map[string]any) { m["aud"] = "other" },
		"wrong iss": func(m map[string]any) { m["iss"] = "https://evil.cloudflareaccess.com" },
	}
	for name, mut := range cases {
		m := map[string]any{}
		for k, val := range good {
			m[k] = val
		}
		mut(m)
		if _, err := v.verify(idp.sign(t, "kid-1", m)); err == nil {
			t.Errorf("%s: expected rejection", name)
		}
	}

	tok := idp.sign(t, "kid-1", good)
	parts := strings.Split(tok, ".")
	tampered := parts[0] + "." + base64.RawURLEncoding.EncodeToString([]byte(`{"aud":"aud-123","exp":9999999999,"iss":"https://myteam.cloudflareaccess.com","email":"evil@x"}`)) + "." + parts[2]
	if _, err := v.verify(tampered); err == nil {
		t.Error("tampered payload accepted")
	}
	if _, err := v.verify(idp.sign(t, "unknown", good)); err == nil {
		t.Error("unknown kid accepted")
	}
}

func TestGuard(t *testing.T) {
	idp := newTestIdP(t)
	v := idp.verifier()
	h := guard(v, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(requestUser(r)))
	}))
	now := time.Now().Unix()
	tok := idp.sign(t, "kid-1", map[string]any{"aud": "aud-123", "exp": now + 300,
		"iss": "https://myteam.cloudflareaccess.com", "email": "a@example.com"})

	do := func(method string, hdr map[string]string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(method, "/api/x", nil)
		for k, val := range hdr {
			req.Header.Set(k, val)
		}
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		return rec
	}

	if rec := do("GET", nil); rec.Code != 401 {
		t.Errorf("no token: %d", rec.Code)
	}
	if rec := do("GET", map[string]string{"Cf-Access-Jwt-Assertion": tok}); rec.Code != 200 || rec.Body.String() != "a@example.com" {
		t.Errorf("valid GET: %d %q", rec.Code, rec.Body.String())
	}
	if rec := do("POST", map[string]string{"Cf-Access-Jwt-Assertion": tok}); rec.Code != 403 {
		t.Errorf("POST without CSRF header: %d", rec.Code)
	}
	if rec := do("POST", map[string]string{"Cf-Access-Jwt-Assertion": tok, csrfHeader: "1", "Sec-Fetch-Site": "cross-site"}); rec.Code != 403 {
		t.Errorf("cross-site POST: %d", rec.Code)
	}
	if rec := do("POST", map[string]string{"Cf-Access-Jwt-Assertion": tok, csrfHeader: "1", "Sec-Fetch-Site": "same-origin"}); rec.Code != 200 {
		t.Errorf("valid POST: %d", rec.Code)
	}
}

func TestNewAccessVerifierIssuer(t *testing.T) {
	for _, in := range []string{"myteam", "myteam.cloudflareaccess.com", "https://myteam.cloudflareaccess.com/"} {
		if got := newAccessVerifier(in, "a").issuer; got != "https://myteam.cloudflareaccess.com" {
			t.Errorf("%q -> %q", in, got)
		}
	}
}
