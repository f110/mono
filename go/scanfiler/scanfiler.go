// Package scanfiler organizes the scanned PDFs in Dropbox. It runs OCR, names the files from the issued date and the title, and moves them to
// the folder of the year.
package scanfiler

import (
	"bytes"
	"context"
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"cuelang.org/go/cue"
	"cuelang.org/go/cue/cuecontext"
	"go.f110.dev/xerrors"
	"golang.org/x/text/unicode/norm"

	"go.f110.dev/mono/go/dropbox"
	"go.f110.dev/mono/go/logger"
	"go.f110.dev/mono/go/sakuraai"
)

const (
	maxFileNameBytes = 255
	dateLayout       = "2006-01-02"

	systemPrompt = `あなたはスキャンした書類を整理するアシスタントです。
OCR で読み取った書類のテキストから次の項目を抽出し、JSON で出力してください。

- issued_date: 書類の発行年月日を YYYY-MM-DD 形式で。和暦は西暦に直してください。
  発行日・作成日・請求日など書類が発行された日だけを対象にし、支払期限・対象期間・入庫日・有効期限などの他の日付は含めないでください。
  読み取れなければ null にしてください。
- issued_date_text: issued_date の根拠になった記載をテキストからそのまま抜き出したもの。issued_date が null なら null にしてください。
- title: 書類名。既存の書類名の一覧に同じ種類の書類があれば、その名前をそのまま使ってください。なければ書類の種類が分かる簡潔な名前を付けてください。`
)

//go:embed schema.cue
var schema []byte

var (
	jst = time.FixedZone("Asia/Tokyo", 9*60*60)

	creationDateRe   = regexp.MustCompile(`/CreationDate\s*\(D:(\d{4})(\d{2})(\d{2})(\d{2})?(\d{2})?(\d{2})?(Z|[+-]\d{2}'?\d{2}'?)?`)
	archivedPrefixRe = regexp.MustCompile(`^\d{8}_`)
	numberSuffixRe   = regexp.MustCompile(`_\d+$`)

	// ocrInputErrorCodes are the exit codes of ocrmypdf which are caused by the input file. Running ocrmypdf again doesn't fix them.
	ocrInputErrorCodes = []int{
		2, // InputFileError
		4, // OutputFileInvalidError
		6, // PriorOcrFoundError
		8, // EncryptedPdfError
	}

	extractionSchema = json.RawMessage(`{
  "type": "object",
  "properties": {
    "issued_date": {"type": ["string", "null"], "description": "YYYY-MM-DD"},
    "issued_date_text": {"type": ["string", "null"]},
    "title": {"type": "string"}
  },
  "required": ["issued_date", "issued_date_text", "title"],
  "additionalProperties": false
}`)
)

type Filer struct {
	dropbox  *dropbox.Client
	ai       *sakuraai.Client
	conf     *Config
	ocrmypdf string
}

func NewFiler(dropboxClient *dropbox.Client, ai *sakuraai.Client, conf *Config) (*Filer, error) {
	ocrmypdf, err := exec.LookPath(conf.OCRmyPDF)
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	return &Filer{dropbox: dropboxClient, ai: ai, conf: conf, ocrmypdf: ocrmypdf}, nil
}

// Run processes all PDFs in the watch folder. If dryRun is true, it doesn't write anything to Dropbox.
func (f *Filer) Run(ctx context.Context, dryRun bool) error {
	entries, err := f.dropbox.ListFolder(ctx, f.conf.Folders.Watch, false)
	if err != nil {
		return err
	}
	archived, err := f.listArchived(ctx)
	if err != nil {
		return err
	}
	titles := uniqueTitles(archived, "")

	failed := 0
	for _, entry := range entries {
		if !entry.IsFile() || !isPDF(entry.Name) {
			continue
		}
		title, err := f.process(ctx, entry, titles, dryRun)
		if err != nil {
			if ctx.Err() != nil {
				return xerrors.WithStack(ctx.Err())
			}
			logger.Log.Error("Failed to process the file", slog.String("path", entry.PathDisplay), logger.E(err))
			failed++
			continue
		}
		if title != "" && !slices.Contains(titles, title) {
			titles = append(titles, title)
		}
	}
	if failed > 0 {
		return xerrors.Newf("failed to process %d files", failed)
	}
	return nil
}

// Eval names the archived files and compares the names with the actual names. The result is written to w as TSV.
// If limit is greater than 0, at most limit files are evaluated.
func (f *Filer) Eval(ctx context.Context, limit int, w io.Writer) error {
	archived, err := f.listArchived(ctx)
	if err != nil {
		return err
	}
	slices.SortFunc(archived, func(a, b *dropbox.Metadata) int { return strings.Compare(a.PathLower, b.PathLower) })
	if limit > 0 && len(archived) > limit {
		archived = archived[:limit]
	}

	var total, dateMatched, titleMatched int
	for _, entry := range archived {
		predicted, err := f.predict(ctx, entry, uniqueTitles(archived, entry.PathLower))
		var ocrErr *OCRError
		var invalidErr *InvalidResultError
		switch {
		case errors.As(err, &ocrErr), errors.As(err, &invalidErr):
			logger.Log.Info("Could not name the file", slog.String("path", entry.PathDisplay), logger.E(err))
		case err != nil:
			return err
		}
		total++

		dateOK := predicted != "" && predicted[:8] == entry.Name[:min(8, len(entry.Name))]
		titleOK := predicted != "" && titleFromFileName(predicted) == titleFromFileName(entry.Name)
		match := "none"
		switch {
		case dateOK && titleOK:
			match = "both"
		case dateOK:
			match = "date"
		case titleOK:
			match = "title"
		}
		if dateOK {
			dateMatched++
		}
		if titleOK {
			titleMatched++
		}
		if _, err := fmt.Fprintf(w, "%s\t%s\t%s\t%s\n", entry.PathDisplay, entry.Name, predicted, match); err != nil {
			return xerrors.WithStack(err)
		}
	}
	logger.Log.Info("Evaluated", slog.Int("total", total), slog.Int("date_matched", dateMatched), slog.Int("title_matched", titleMatched))
	return nil
}

func (f *Filer) process(ctx context.Context, entry *dropbox.Metadata, titles []string, dryRun bool) (string, error) {
	dir, err := os.MkdirTemp("", "scanfiler-")
	if err != nil {
		return "", xerrors.WithStack(err)
	}
	defer os.RemoveAll(dir)

	logger.Log.Info("Process the file", slog.String("path", entry.PathDisplay))
	info, err := f.analyze(ctx, entry, titles, dir)
	var ocrErr *OCRError
	var invalidErr *InvalidResultError
	switch {
	case errors.As(err, &ocrErr):
		to := path.Join(f.conf.Folders.Review, entry.Name)
		logger.Log.Info("Move the file to the review folder", slog.String("path", entry.PathDisplay), slog.String("to", to), logger.E(err))
		if dryRun {
			return "", nil
		}
		return "", f.dropbox.Move(ctx, entry.PathDisplay, to)
	case errors.As(err, &invalidErr):
		logger.Log.Info("Save the file to the review folder", slog.String("path", entry.PathDisplay), logger.E(err))
		if dryRun {
			return "", nil
		}
		base := strings.TrimSuffix(entry.Name, path.Ext(entry.Name))
		if err := f.upload(ctx, filepath.Join(dir, "output.pdf"), f.conf.Folders.Review, func(n int) string { return numberedName(base, n) }); err != nil {
			return "", err
		}
		return "", f.dropbox.Delete(ctx, entry.PathDisplay, entry.Rev)
	case err != nil:
		return "", err
	}

	folder := path.Join(f.conf.Folders.Archive, strconv.Itoa(info.Date.Year()))
	logger.Log.Info("Named the file", slog.String("path", entry.PathDisplay), slog.String("to", path.Join(folder, fileName(info.Date, info.Title, 1))))
	if dryRun {
		return info.Title, nil
	}
	if err := f.upload(ctx, filepath.Join(dir, "output.pdf"), folder, func(n int) string { return fileName(info.Date, info.Title, n) }); err != nil {
		return "", err
	}
	if err := f.dropbox.Delete(ctx, entry.PathDisplay, entry.Rev); err != nil {
		return "", err
	}
	return info.Title, nil
}

// predict returns the name of the file which scanfiler would give.
func (f *Filer) predict(ctx context.Context, entry *dropbox.Metadata, titles []string) (string, error) {
	dir, err := os.MkdirTemp("", "scanfiler-")
	if err != nil {
		return "", xerrors.WithStack(err)
	}
	defer os.RemoveAll(dir)

	info, err := f.analyze(ctx, entry, titles, dir)
	if err != nil {
		return "", err
	}
	return fileName(info.Date, info.Title, 1), nil
}

// analyze downloads the file to dir, runs OCR and extracts the information. The OCR'd PDF is dir/output.pdf.
func (f *Filer) analyze(ctx context.Context, entry *dropbox.Metadata, titles []string, dir string) (*documentInfo, error) {
	buf := new(bytes.Buffer)
	if _, err := f.dropbox.Download(ctx, entry.PathDisplay, buf); err != nil {
		return nil, err
	}
	input := filepath.Join(dir, "input.pdf")
	if err := os.WriteFile(input, buf.Bytes(), 0600); err != nil {
		return nil, xerrors.WithStack(err)
	}
	sidecar := filepath.Join(dir, "sidecar.txt")
	if err := f.ocr(ctx, input, filepath.Join(dir, "output.pdf"), sidecar); err != nil {
		return nil, err
	}
	text, err := os.ReadFile(sidecar)
	if err != nil {
		return nil, xerrors.WithStack(err)
	}

	content, err := f.ai.ChatCompletion(ctx, f.conf.Sakura.Model, []sakuraai.Message{
		{Role: "system", Content: systemPrompt},
		{Role: "user", Content: "既存の書類名の一覧:\n" + strings.Join(titles, "\n") + "\n\n書類のテキスト:\n" + string(text)},
	}, sakuraai.NewJSONSchemaFormat("document", extractionSchema))
	if err != nil {
		return nil, err
	}
	return parseExtraction(content, string(text), scanDate(buf.Bytes(), entry.ServerModified))
}

func (f *Filer) ocr(ctx context.Context, input, output, sidecar string) error {
	cmd := exec.CommandContext(ctx, f.ocrmypdf,
		"--ocr-engine", "appleocr",
		"--redo-ocr",
		"-l", "jpn+eng",
		"--appleocr-recognition-mode", "accurate",
		"--output-type", "pdf",
		"--optimize", "0",
		"--sidecar", sidecar,
		input, output,
	)
	out, err := cmd.CombinedOutput()
	if err == nil {
		return nil
	}
	var exitErr *exec.ExitError
	if errors.As(err, &exitErr) && ctx.Err() == nil && slices.Contains(ocrInputErrorCodes, exitErr.ExitCode()) {
		return xerrors.WithStack(&OCRError{ExitCode: exitErr.ExitCode(), Output: string(out)})
	}
	return xerrors.WithMessagef(err, "ocrmypdf: %s", out)
}

// upload uploads the local file to folder. name returns the file name for the sequence number which starts from 1.
// The sequence number is incremented while the file already exists.
func (f *Filer) upload(ctx context.Context, local, folder string, name func(n int) string) error {
	for n := 1; ; n++ {
		file, err := os.Open(local)
		if err != nil {
			return xerrors.WithStack(err)
		}
		p := path.Join(folder, name(n))
		_, err = f.dropbox.Upload(ctx, p, file)
		file.Close()
		var apiErr *dropbox.Error
		if errors.As(err, &apiErr) && apiErr.IsConflict() {
			continue
		}
		if err != nil {
			return err
		}
		logger.Log.Info("Uploaded", slog.String("path", p))
		return nil
	}
}

func (f *Filer) listArchived(ctx context.Context) ([]*dropbox.Metadata, error) {
	entries, err := f.dropbox.ListFolder(ctx, f.conf.Folders.Archive, true)
	var apiErr *dropbox.Error
	if errors.As(err, &apiErr) && apiErr.IsNotFound() {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var files []*dropbox.Metadata
	for _, v := range entries {
		if v.IsFile() && isPDF(v.Name) {
			files = append(files, v)
		}
	}
	return files, nil
}

// LoadConfig reads the config file at p and validates it with the schema.
func LoadConfig(p string) (*Config, error) {
	buf, err := os.ReadFile(p)
	if err != nil {
		return nil, xerrors.WithStack(err)
	}
	cueCtx := cuecontext.New()
	rawConf := cueCtx.CompileBytes(buf, cue.Filename(p))
	if rawConf.Err() != nil {
		return nil, xerrors.WithStack(rawConf.Err())
	}
	parsed := cueCtx.CompileBytes(schema).Unify(rawConf)
	if err := parsed.Validate(cue.Concrete(true)); err != nil {
		return nil, xerrors.WithStack(err)
	}
	conf := &Config{}
	if err := parsed.Decode(conf); err != nil {
		return nil, xerrors.WithStack(err)
	}
	if rest, ok := strings.CutPrefix(conf.Dropbox.TokenFile, "~/"); ok {
		home, err := os.UserHomeDir()
		if err != nil {
			return nil, xerrors.WithStack(err)
		}
		conf.Dropbox.TokenFile = filepath.Join(home, rest)
	}
	return conf, nil
}

type Config struct {
	Dropbox struct {
		AppKey    string `json:"app_key"`
		TokenFile string `json:"token_file"`
	} `json:"dropbox"`
	Folders struct {
		Watch   string `json:"watch"`
		Archive string `json:"archive"`
		Review  string `json:"review"`
	} `json:"folders"`
	Sakura struct {
		APIKey string `json:"api_key"`
		Model  string `json:"model"`
	} `json:"sakura"`
	OCRmyPDF string `json:"ocrmypdf"`
}

// OCRError is the error of ocrmypdf which is caused by the input file.
type OCRError struct {
	ExitCode int
	Output   string
}

func (e *OCRError) Error() string {
	return fmt.Sprintf("ocrmypdf exited with %d: %s", e.ExitCode, e.Output)
}

// InvalidResultError is the error when the extracted information doesn't pass the validation.
type InvalidResultError struct {
	Reason  string
	Content string
}

func (e *InvalidResultError) Error() string {
	return fmt.Sprintf("invalid extraction result: %s: %s", e.Reason, e.Content)
}

type documentInfo struct {
	// Date is the issued date. If the issued date is not found, it's the scanned date.
	Date  time.Time
	Title string
}

// parseExtraction parses the output of the model and validates it.
func parseExtraction(content, text string, scanned time.Time) (*documentInfo, error) {
	invalid := func(reason string) error {
		return xerrors.WithStack(&InvalidResultError{Reason: reason, Content: content})
	}

	var raw map[string]json.RawMessage
	if err := json.Unmarshal([]byte(content), &raw); err != nil {
		return nil, invalid("not a JSON object")
	}
	var issuedDate, issuedDateText *string
	var title string
	for k, v := range map[string]any{"issued_date": &issuedDate, "issued_date_text": &issuedDateText, "title": &title} {
		r, ok := raw[k]
		if !ok {
			return nil, invalid(k + " is missing")
		}
		if err := json.Unmarshal(r, v); err != nil {
			return nil, invalid(k + " has the wrong type")
		}
	}

	title = sanitizeTitle(title)
	if title == "" {
		return nil, invalid("title is empty")
	}
	scannedDate := time.Date(scanned.In(jst).Year(), scanned.In(jst).Month(), scanned.In(jst).Day(), 0, 0, 0, 0, jst)
	if issuedDate == nil {
		return &documentInfo{Date: scannedDate, Title: title}, nil
	}
	d, err := time.ParseInLocation(dateLayout, *issuedDate, jst)
	if err != nil {
		return nil, invalid("issued_date is not a valid date")
	}
	if d.After(scannedDate) {
		return nil, invalid("issued_date is after the scanned date")
	}
	if issuedDateText == nil || removeSpaces(*issuedDateText) == "" || !strings.Contains(removeSpaces(text), removeSpaces(*issuedDateText)) {
		return nil, invalid("issued_date_text is not found in the text")
	}
	return &documentInfo{Date: d, Title: title}, nil
}

// scanDate returns the scanned date from CreationDate of the PDF. If it's not found, fallback is returned. The result is in Asia/Tokyo.
// CreationDate which doesn't have the time zone is treated as UTC.
func scanDate(pdf []byte, fallback time.Time) time.Time {
	m := creationDateRe.FindSubmatch(pdf)
	if m == nil {
		return fallback.In(jst)
	}
	num := func(b []byte) int {
		n, _ := strconv.Atoi(string(b))
		return n
	}
	loc := time.UTC
	if tz := strings.ReplaceAll(string(m[7]), "'", ""); tz != "" && tz != "Z" {
		offset := num([]byte(tz[1:3]))*60*60 + num([]byte(tz[3:5]))*60
		if tz[0] == '-' {
			offset = -offset
		}
		loc = time.FixedZone("", offset)
	}
	t := time.Date(num(m[1]), time.Month(num(m[2])), num(m[3]), num(m[4]), num(m[5]), num(m[6]), 0, loc)
	return t.In(jst)
}

// fileName returns the name of the archived file. n is the sequence number and it's omitted if n is less than 2.
func fileName(date time.Time, title string, n int) string {
	return numberedName(date.Format("20060102")+"_"+sanitizeTitle(title), n)
}

// numberedName returns base with the sequence number and the extension. base is truncated to fit the limit of Dropbox.
func numberedName(base string, n int) string {
	suffix := ".pdf"
	if n > 1 {
		suffix = fmt.Sprintf("_%d.pdf", n)
	}
	for len(base)+len(suffix) > maxFileNameBytes {
		_, size := utf8.DecodeLastRuneInString(base)
		base = base[:len(base)-size]
	}
	return base + suffix
}

func sanitizeTitle(title string) string {
	return strings.TrimSpace(strings.Map(func(r rune) rune {
		if unicode.IsControl(r) || strings.ContainsRune(`/\:*?"<>|`, r) {
			return '_'
		}
		return r
	}, norm.NFC.String(title)))
}

// titleFromFileName returns the title in the name of the archived file. It removes the date prefix, the sequence number and the extension.
func titleFromFileName(name string) string {
	name = norm.NFC.String(strings.TrimSuffix(name, path.Ext(name)))
	return numberSuffixRe.ReplaceAllString(archivedPrefixRe.ReplaceAllString(name, ""), "")
}

// uniqueTitles returns the sorted titles of entries except the entry whose path_lower is exclude.
func uniqueTitles(entries []*dropbox.Metadata, exclude string) []string {
	var titles []string
	for _, v := range entries {
		if v.PathLower == exclude {
			continue
		}
		if t := titleFromFileName(v.Name); t != "" && !slices.Contains(titles, t) {
			titles = append(titles, t)
		}
	}
	slices.Sort(titles)
	return titles
}

func isPDF(name string) bool {
	return strings.EqualFold(path.Ext(name), ".pdf")
}

func removeSpaces(s string) string {
	return strings.Map(func(r rune) rune {
		if unicode.IsSpace(r) {
			return -1
		}
		return r
	}, s)
}
