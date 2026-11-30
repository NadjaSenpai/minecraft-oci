package main

// Cloudflare Access の JWT (Cf-Access-Jwt-Assertion ヘッダー) を検証する。
// Access のアプリ設定が外れてもダッシュボードが無防備にならないよう、daemon 側でも
// 署名 (RS256)・aud・iss・exp を確認する (多層防御)。標準ライブラリのみで実装。

import (
	"context"
	"crypto"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"math/big"
	"net/http"
	"strings"
	"sync"
	"time"
)

type accessVerifier struct {
	issuer   string // https://<team>.cloudflareaccess.com
	certsURL string
	aud      string
	now      func() time.Time

	mu        sync.Mutex
	keys      map[string]*rsa.PublicKey
	fetchedAt time.Time
}

// newAccessVerifier は team ("myteam" / "myteam.cloudflareaccess.com" / URL) と
// Access アプリの AUD タグから検証器を作る。
func newAccessVerifier(team, aud string) *accessVerifier {
	team = strings.TrimSpace(team)
	team = strings.TrimPrefix(team, "https://")
	team = strings.TrimSuffix(team, "/")
	if !strings.Contains(team, ".") {
		team += ".cloudflareaccess.com"
	}
	iss := "https://" + team
	return &accessVerifier{
		issuer:   iss,
		certsURL: iss + "/cdn-cgi/access/certs",
		aud:      strings.TrimSpace(aud),
		now:      time.Now,
	}
}

type audience []string

// aud は文字列または文字列配列のどちらでも来うる。
func (a *audience) UnmarshalJSON(b []byte) error {
	var one string
	if err := json.Unmarshal(b, &one); err == nil {
		*a = audience{one}
		return nil
	}
	var many []string
	if err := json.Unmarshal(b, &many); err != nil {
		return err
	}
	*a = many
	return nil
}

type accessClaims struct {
	Aud   audience `json:"aud"`
	Exp   int64    `json:"exp"`
	Nbf   int64    `json:"nbf"`
	Iss   string   `json:"iss"`
	Email string   `json:"email"`
}

func (v *accessVerifier) verify(token string) (*accessClaims, error) {
	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		return nil, errors.New("malformed token")
	}
	var hdr struct {
		Alg string `json:"alg"`
		Kid string `json:"kid"`
	}
	if err := decodeSegment(parts[0], &hdr); err != nil {
		return nil, fmt.Errorf("bad header: %w", err)
	}
	if hdr.Alg != "RS256" {
		return nil, fmt.Errorf("unexpected alg %q", hdr.Alg)
	}
	sig, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil {
		return nil, errors.New("bad signature encoding")
	}
	key, err := v.key(hdr.Kid)
	if err != nil {
		return nil, err
	}
	sum := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	if err := rsa.VerifyPKCS1v15(key, crypto.SHA256, sum[:], sig); err != nil {
		return nil, errors.New("bad signature")
	}

	var c accessClaims
	if err := decodeSegment(parts[1], &c); err != nil {
		return nil, fmt.Errorf("bad claims: %w", err)
	}
	const skew = 60 // seconds
	now := v.now().Unix()
	if c.Exp == 0 || now > c.Exp+skew {
		return nil, errors.New("token expired")
	}
	if c.Nbf != 0 && now+skew < c.Nbf {
		return nil, errors.New("token not yet valid")
	}
	if c.Iss != v.issuer {
		return nil, fmt.Errorf("unexpected issuer %q", c.Iss)
	}
	if !contains([]string(c.Aud), v.aud) {
		return nil, errors.New("audience mismatch")
	}
	return &c, nil
}

// key は kid に対応する公開鍵を返す。未知の kid (鍵ローテーション) や古いキャッシュは
// 再取得するが、取得は最短 30 秒間隔に抑える。取得失敗時は手持ちのキャッシュで続行。
func (v *accessVerifier) key(kid string) (*rsa.PublicKey, error) {
	v.mu.Lock()
	defer v.mu.Unlock()
	age := v.now().Sub(v.fetchedAt)
	if k, ok := v.keys[kid]; ok && age < 6*time.Hour {
		return k, nil
	}
	if v.keys == nil || age > 30*time.Second {
		keys, err := fetchAccessKeys(v.certsURL)
		if err != nil {
			if k, ok := v.keys[kid]; ok {
				return k, nil
			}
			return nil, fmt.Errorf("fetch access certs: %w", err)
		}
		v.keys, v.fetchedAt = keys, v.now()
	}
	if k, ok := v.keys[kid]; ok {
		return k, nil
	}
	return nil, errors.New("unknown signing key")
}

func fetchAccessKeys(certsURL string) (map[string]*rsa.PublicKey, error) {
	var set struct {
		Keys []struct {
			Kid string `json:"kid"`
			Kty string `json:"kty"`
			N   string `json:"n"`
			E   string `json:"e"`
		} `json:"keys"`
	}
	if err := getJSON(certsURL, &set); err != nil {
		return nil, err
	}
	out := map[string]*rsa.PublicKey{}
	for _, k := range set.Keys {
		if k.Kty != "RSA" {
			continue
		}
		nb, err1 := base64.RawURLEncoding.DecodeString(k.N)
		eb, err2 := base64.RawURLEncoding.DecodeString(k.E)
		if err1 != nil || err2 != nil {
			continue
		}
		e := new(big.Int).SetBytes(eb)
		if !e.IsInt64() || e.Int64() < 3 || e.Int64() > 1<<31-1 {
			continue
		}
		out[k.Kid] = &rsa.PublicKey{N: new(big.Int).SetBytes(nb), E: int(e.Int64())}
	}
	if len(out) == 0 {
		return nil, errors.New("no usable RSA keys")
	}
	return out, nil
}

func decodeSegment(s string, v any) error {
	b, err := base64.RawURLEncoding.DecodeString(s)
	if err != nil {
		return err
	}
	return json.Unmarshal(b, v)
}

// --- middleware ---------------------------------------------------------------

type userKey struct{}

// csrfHeader は UI の fetch が状態変更リクエストに必ず付けるヘッダー。
// 別オリジンからはプリフライト無しで付けられないため CSRF 対策になる (CORS は返さない)。
const csrfHeader = "X-Dashboard-Request"

// guard は CSRF チェックと Cloudflare Access 検証をかける。access が nil なら認証は省略。
func guard(access *accessVerifier, next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			if r.Header.Get(csrfHeader) != "1" {
				httpErr(w, http.StatusForbidden, "missing "+csrfHeader+" header")
				return
			}
			if s := r.Header.Get("Sec-Fetch-Site"); s == "cross-site" || s == "same-site" {
				httpErr(w, http.StatusForbidden, "cross-site request rejected")
				return
			}
		}
		if access != nil {
			tok := r.Header.Get("Cf-Access-Jwt-Assertion")
			if tok == "" {
				httpErr(w, http.StatusUnauthorized, "missing Cloudflare Access token")
				return
			}
			c, err := access.verify(tok)
			if err != nil {
				httpErr(w, http.StatusUnauthorized, "invalid Cloudflare Access token: "+err.Error())
				return
			}
			r = r.WithContext(context.WithValue(r.Context(), userKey{}, c.Email))
		}
		next.ServeHTTP(w, r)
	})
}

func requestUser(r *http.Request) string {
	s, _ := r.Context().Value(userKey{}).(string)
	return s
}
