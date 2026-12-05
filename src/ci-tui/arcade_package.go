package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"sync/atomic"
	"time"
	"unicode"
)

type arcadeChoice struct {
	Name  string   `json:"name"`
	Color string   `json:"color"`
	Args  []string `json:"args"`
}
type arcadePin struct {
	SchemaVersion int            `json:"schemaVersion"`
	Repo          string         `json:"repo"`
	Tag           string         `json:"tag"`
	Asset         string         `json:"asset"`
	Size          int64          `json:"size"`
	SHA256        string         `json:"sha256"`
	CacheSubdir   string         `json:"cacheSubdir"`
	Games         []arcadeChoice `json:"games"`
}

var arcadeSegment = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,100}$`)
var arcadeColor = regexp.MustCompile(`^#[0-9a-fA-F]{6}$`)
var arcadeOption = regexp.MustCompile(`^--[a-z][a-z0-9-]{0,40}$`)

func (p arcadePin) valid() bool {
	repo := strings.Split(p.Repo, "/")
	if p.SchemaVersion != 1 || len(repo) != 2 || !arcadeSegment.MatchString(repo[0]) || !arcadeSegment.MatchString(repo[1]) || !arcadeSegment.MatchString(p.Tag) || !arcadeSegment.MatchString(p.Asset) || !filepath.IsLocal(p.Asset) || !strings.HasSuffix(strings.ToLower(p.Asset), ".exe") {
		return false
	}
	if p.Size <= 0 || p.Size > 128<<20 || len(p.Games) < 1 || len(p.Games) > 9 {
		return false
	}
	hash, err := hex.DecodeString(p.SHA256)
	if err != nil || len(hash) != sha256.Size || p.SHA256 != strings.ToLower(p.SHA256) {
		return false
	}
	if p.CacheSubdir != "" {
		for _, part := range strings.Split(p.CacheSubdir, "/") {
			if !arcadeSegment.MatchString(part) || !filepath.IsLocal(part) || strings.HasSuffix(part, ".") {
				return false
			}
		}
	}
	for _, g := range p.Games {
		if strings.TrimSpace(g.Name) == "" || len([]rune(g.Name)) > 48 || strings.IndexFunc(g.Name, unicode.IsControl) >= 0 || !arcadeColor.MatchString(g.Color) || len(g.Args) > 4 {
			return false
		}
		for _, a := range g.Args {
			if !arcadeOption.MatchString(a) || a == "--gate" {
				return false
			}
		}
	}
	return true
}

func (p arcadePin) matches(path string) bool {
	f, err := os.Open(path)
	if err != nil {
		return false
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() != p.Size {
		return false
	}
	h := sha256.New()
	n, err := io.Copy(h, io.LimitReader(f, p.Size+1))
	return err == nil && n == p.Size && hex.EncodeToString(h.Sum(nil)) == p.SHA256
}

// Используется тот же токен GitHub, что и у обновления гейта. PowerShell отдаёт его только в закрытый канал.
func siteArcadeToken(ctx context.Context, baseDir string) (string, error) {
	const script = `$ErrorActionPreference='Stop'
$script:Root=(Get-Location).Path
. (Join-Path $script:Root 'common.ps1')
foreach ($name in 'config.psd1','config.site.psd1') {
  $file=Join-Path $script:Root $name
  if (Test-Path -LiteralPath $file) {
    $settings=Import-PowerShellDataFile -LiteralPath $file
    if ($settings.GitHubTokenPassFile) {
      [Console]::Write((Get-PlainPassword ([string]$settings.GitHubTokenPassFile)))
      break
    }
  }
}`
	cmd := exec.CommandContext(ctx, "powershell.exe", "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", script)
	cmd.Dir = baseDir
	cmd.WaitDelay = 2 * time.Second
	cmd.Env = envWithoutPSModulePath(os.Environ())
	hideChildWindow(cmd)
	data, err := cmd.Output()
	if err != nil {
		return "", errors.New("проверьте доступ GitHub в настройках обновления гейта")
	}
	return strings.TrimSpace(string(data)), nil
}

// Заголовок с токеном остаётся на адресе API, даже если GitHub выдаёт подписанный адрес другого сервера.
func arcadeHTTP(api string) *http.Client {
	origin, _ := url.Parse(api)
	return &http.Client{Timeout: 90 * time.Second, CheckRedirect: func(req *http.Request, via []*http.Request) error {
		if len(via) > 7 || (origin.Scheme == "https" && req.URL.Scheme != "https") {
			return errors.New("недопустимое перенаправление")
		}
		if origin.Scheme != req.URL.Scheme || origin.Host != req.URL.Host {
			req.Header.Del("Authorization")
		}
		return nil
	}}
}

func arcadeGET(ctx context.Context, client *http.Client, addr, token, accept string) (io.ReadCloser, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, addr, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", accept)
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, errors.New("не удалось подключиться к серверу игр")
	}
	if resp.StatusCode != http.StatusOK {
		resp.Body.Close()
		return nil, fmt.Errorf("сервер игр ответил HTTP %d. Проверьте доступ к релизу", resp.StatusCode)
	}
	return resp.Body, nil
}

const (
	arcadeCheckCache int32 = iota
	arcadeGetAccess
	arcadeCheckRelease
	arcadeDownload
	arcadeSave
)

// Команда загрузки обновляет только состояние своего посещения комнаты.
type arcadePreparation struct {
	started  time.Time
	stage    atomic.Int32
	received atomic.Int64
}

func (p *arcadePreparation) Write(data []byte) (int, error) {
	p.received.Add(int64(len(data)))
	return len(data), nil
}

func (p arcadePin) ensure(ctx context.Context, cacheRoot, api string, auth func(context.Context) (string, error), progress *arcadePreparation) (string, error) {
	if !p.valid() {
		return "", errors.New("неверное описание игрового пакета")
	}
	subdir := p.CacheSubdir
	if subdir == "" {
		subdir = "ci-tui/arcade"
	}
	dir := filepath.Join(cacheRoot, filepath.FromSlash(subdir), p.SHA256)
	path := filepath.Join(dir, p.Asset)
	if p.matches(path) {
		return path, nil
	}
	progress.stage.Store(arcadeGetAccess)
	token, err := auth(ctx)
	if err != nil {
		return "", err
	}
	progress.stage.Store(arcadeCheckRelease)
	client := arcadeHTTP(api)
	base := api + "/repos/" + p.Repo + "/releases/"
	meta, err := arcadeGET(ctx, client, base+"tags/"+p.Tag, token, "application/vnd.github+json")
	if err != nil {
		return "", err
	}
	var release struct {
		Assets []struct {
			ID   int64
			Name string
			Size int64
		}
	}
	err = json.NewDecoder(io.LimitReader(meta, 2<<20)).Decode(&release)
	meta.Close()
	if err != nil {
		return "", errors.New("не удалось прочитать состав игрового релиза")
	}
	var id int64
	for _, a := range release.Assets {
		if a.Name == p.Asset && a.Size == p.Size && a.ID > 0 {
			id = a.ID
			break
		}
	}
	if id == 0 {
		return "", errors.New("в релизе нет ожидаемого игрового файла")
	}
	progress.stage.Store(arcadeDownload)
	body, err := arcadeGET(ctx, client, fmt.Sprintf("%sassets/%d", base, id), token, "application/octet-stream")
	if err != nil {
		return "", err
	}
	defer body.Close()
	if err = os.MkdirAll(dir, 0700); err != nil {
		return "", errors.New("не удалось создать папку кэша игр")
	}
	tmp, err := os.CreateTemp(dir, ".download-*")
	if err != nil {
		return "", errors.New("не удалось записать игру в кэш")
	}
	defer os.Remove(tmp.Name())
	hash := sha256.New()
	n, copyErr := io.Copy(io.MultiWriter(tmp, hash, progress), io.LimitReader(body, p.Size+1))
	progress.stage.Store(arcadeSave)
	closeErr := tmp.Close()
	if copyErr != nil || closeErr != nil || n != p.Size || hex.EncodeToString(hash.Sum(nil)) != p.SHA256 {
		return "", errors.New("файл игры не прошёл проверку размера и SHA-256")
	}
	if err := ctx.Err(); err != nil {
		return "", err
	}
	if err = os.Rename(tmp.Name(), path); err != nil && !p.matches(path) {
		return "", errors.New("не удалось сохранить проверенную игру в кэше")
	}
	return path, nil
}
