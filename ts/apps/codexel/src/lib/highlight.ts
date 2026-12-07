import { useCallback, useEffect, useState, useSyncExternalStore, type CSSProperties } from 'react'
import { createHighlighterCore, getTokenStyleObject, type HighlighterCore, type LanguageInput, type ThemeRegistrationResolved } from 'shiki/core'
import { createJavaScriptRegexEngine } from 'shiki/engine/javascript'
import { bundledThemesInfo } from 'shiki/themes'

const themeKey = 'codexel.highlight.theme'

// themes are the themes which can be selected. The dark themes are excluded because the background of Codexel is light.
export const themes = bundledThemesInfo.filter((t) => t.type === 'light')

// grammars are loaded when the file of the language is shown first.
const grammars = {
  go: () => import('shiki/langs/go.mjs'),
  typescript: () => import('shiki/langs/typescript.mjs'),
  tsx: () => import('shiki/langs/tsx.mjs'),
  javascript: () => import('shiki/langs/javascript.mjs'),
  jsx: () => import('shiki/langs/jsx.mjs'),
  // python gives the scope of the function to the calls of the functions which are not built-in. The files of Bazel
  // consist mostly of them, and the themes color only the scope of the function.
  python: async () => {
    const [lang] = (await import('shiki/langs/python.mjs')).default
    const functionName = lang.repository['function-name']
    const patterns = functionName.patterns?.map((p) =>
      p.name === 'meta.function-call.generic.python' ? { ...p, name: `${p.name} entity.name.function.call.python` } : p,
    )
    return { ...lang, repository: { ...lang.repository, 'function-name': { ...functionName, patterns } } }
  },
  rust: () => import('shiki/langs/rust.mjs'),
  ruby: () => import('shiki/langs/ruby.mjs'),
  java: () => import('shiki/langs/java.mjs'),
  kotlin: () => import('shiki/langs/kotlin.mjs'),
  c: () => import('shiki/langs/c.mjs'),
  cpp: () => import('shiki/langs/cpp.mjs'),
  csharp: () => import('shiki/langs/csharp.mjs'),
  swift: () => import('shiki/langs/swift.mjs'),
  php: () => import('shiki/langs/php.mjs'),
  lua: () => import('shiki/langs/lua.mjs'),
  shellscript: () => import('shiki/langs/shellscript.mjs'),
  json: () => import('shiki/langs/json.mjs'),
  yaml: () => import('shiki/langs/yaml.mjs'),
  toml: () => import('shiki/langs/toml.mjs'),
  ini: () => import('shiki/langs/ini.mjs'),
  markdown: () => import('shiki/langs/markdown.mjs'),
  css: () => import('shiki/langs/css.mjs'),
  scss: () => import('shiki/langs/scss.mjs'),
  html: () => import('shiki/langs/html.mjs'),
  xml: () => import('shiki/langs/xml.mjs'),
  sql: () => import('shiki/langs/sql.mjs'),
  proto: () => import('shiki/langs/proto.mjs'),
  graphql: () => import('shiki/langs/graphql.mjs'),
  make: () => import('shiki/langs/make.mjs'),
} satisfies Record<string, LanguageInput>

type Language = keyof typeof grammars

const languages: Record<string, Language> = {
  go: 'go',
  ts: 'typescript',
  tsx: 'tsx',
  js: 'javascript',
  jsx: 'jsx',
  mjs: 'javascript',
  py: 'python',
  rs: 'rust',
  rb: 'ruby',
  java: 'java',
  kt: 'kotlin',
  c: 'c',
  h: 'c',
  cc: 'cpp',
  cpp: 'cpp',
  hpp: 'cpp',
  cs: 'csharp',
  swift: 'swift',
  php: 'php',
  lua: 'lua',
  sh: 'shellscript',
  bash: 'shellscript',
  zsh: 'shellscript',
  json: 'json',
  yaml: 'yaml',
  yml: 'yaml',
  toml: 'toml',
  ini: 'ini',
  md: 'markdown',
  css: 'css',
  scss: 'scss',
  html: 'html',
  xml: 'xml',
  svg: 'xml',
  sql: 'sql',
  proto: 'proto',
  graphql: 'graphql',
  bzl: 'python',
  bazel: 'python',
}

const fileNames: Record<string, Language> = {
  Makefile: 'make',
  'BUILD.bazel': 'python',
  BUILD: 'python',
  'MODULE.bazel': 'python',
  WORKSPACE: 'python',
}

// selected is the id of the selected theme. It is changed after the theme is loaded, so the highlighter always has it.
let selected = themes.find((t) => t.id === localStorage.getItem(themeKey))?.id ?? 'light-plus'
let requested = selected
const listeners = new Set<() => void>()
let highlighter: HighlighterCore | undefined
const created = createHighlighterCore({
  engine: createJavaScriptRegexEngine(),
  themes: themes.filter((t) => t.id === selected).map((t) => t.import),
}).then((h) => (highlighter = h))
const loading = new Map<Language, Promise<void>>()

// selectHighlightTheme selects the theme after loading it. The selection is kept in the local storage. The theme
// selected later wins if the themes are selected before the previous one is loaded.
export const selectHighlightTheme = async (id: string) => {
  const theme = themes.find((t) => t.id === id)
  if (!theme) {
    return
  }
  requested = id
  const h = await created
  await h.loadTheme(theme.import)
  if (requested !== id) {
    return
  }
  selected = id
  localStorage.setItem(themeKey, id)
  listeners.forEach((l) => l())
}

// useHighlightTheme returns the id of the selected theme.
export const useHighlightTheme = (): string =>
  useSyncExternalStore(
    (l) => {
      listeners.add(l)
      return () => listeners.delete(l)
    },
    () => selected,
  )

export type Token = { text: string; style?: CSSProperties }

// SemanticToken is the token classified by the language server. line is from 1, and startCharacter and endCharacter are
// the offsets in the line counted in UTF-16 code units. type and modifiers are the names defined by the protocol.
export type SemanticToken = { line: number; startCharacter: number; endCharacter: number; type: string; modifiers: string[] }

// semanticScopes are the TextMate scopes of the semantic tokens which VS Code uses when the theme doesn't have the color
// of the semantic token. The selectors are ordered from the specific one.
const semanticScopes: [type: string, modifiers: string[], scopes: string[]][] = [
  ['variable', ['readonly', 'defaultLibrary'], ['support.constant']],
  ['variable', ['readonly'], ['variable.other.constant']],
  ['property', ['readonly'], ['variable.other.constant.property']],
  ['type', ['defaultLibrary'], ['support.type']],
  ['function', ['defaultLibrary'], ['support.function']],
  ['namespace', [], ['entity.name.namespace']],
  ['type', [], ['entity.name.type', 'support.type']],
  ['typeParameter', [], ['entity.name.type.parameter']],
  ['parameter', [], ['variable.parameter']],
  ['variable', [], ['variable.other.readwrite', 'entity.name.variable']],
  ['property', [], ['variable.other.property']],
  ['function', [], ['entity.name.function', 'support.function']],
  ['method', [], ['entity.name.function.member', 'support.function']],
]

// useTokenizer returns the function which highlights the text of the file at path with the selected theme and returns
// the tokens of each line. The text is not highlighted until the grammar of the language is loaded. The constructs over
// the lines (e.g. the block comment) are recognized only within the text, so the text should be the whole file if it is
// available. semanticTokens of the text override the colors if the theme enables the semantic highlighting. The
// function is changed only when the grammar is loaded or the theme is changed.
export const useTokenizer = (path: string): ((text: string, semanticTokens?: SemanticToken[]) => Token[][]) => {
  const name = path.split('/').pop() ?? ''
  const lang: Language | undefined = fileNames[name] ?? languages[name.split('.').pop() ?? '']
  const theme = useHighlightTheme()
  const [loaded, setLoaded] = useState<Language>()
  const h = lang && (loaded === lang || highlighter?.getLoadedLanguages().includes(lang)) ? highlighter : undefined
  useEffect(() => {
    if (!lang || h) {
      return
    }
    let active = true
    let p = loading.get(lang)
    if (!p) {
      p = created.then((h) => h.loadLanguage(grammars[lang]))
      loading.set(lang, p)
    }
    void p.then(() => active && setLoaded(lang))
    return () => {
      active = false
    }
  }, [lang, h])

  return useCallback(
    (text, semanticTokens) => {
      if (!h || !lang) {
        return text.split('\n').map((l) => [{ text: l }])
      }
      const lines: Token[][] = h.codeToTokensBase(text, { lang, theme }).map((line) =>
        line.map((t) => {
          const s = getTokenStyleObject(t)
          return {
            text: t.content,
            style: { color: s.color, fontStyle: s['font-style'], fontWeight: s['font-weight'], textDecoration: s['text-decoration'] },
          }
        }),
      )
      const t = h.getTheme(theme)
      if (!semanticTokens || !t.semanticHighlighting) {
        return lines
      }
      const styles = new Map<string, CSSProperties | undefined>()
      const ranges = new Map<number, { start: number; end: number; style: CSSProperties }[]>()
      for (const v of semanticTokens) {
        const key = [v.type, ...v.modifiers].join('.')
        if (!styles.has(key)) {
          styles.set(key, semanticStyle(t, lang, v.type, v.modifiers))
        }
        const style = styles.get(key)
        if (style) {
          ranges.set(v.line - 1, [...(ranges.get(v.line - 1) ?? []), { start: v.startCharacter, end: v.endCharacter, style }])
        }
      }
      return lines.map((l, i) => overlay(l, ranges.get(i) ?? []))
    },
    [h, lang, theme],
  )
}

// semanticStyle returns the style of the semantic token in the theme. The color in semanticTokenColors of the theme is
// used first, and the color of the TextMate scope of the token is used otherwise in the same way as VS Code. Only the
// foreground and the font style are supported.
const semanticStyle = (theme: ThemeRegistrationResolved, lang: string, type: string, modifiers: string[]): CSSProperties | undefined => {
  let best: { score: number; value: string | { foreground?: string; fontStyle?: string } } | undefined
  for (const [selector, value] of Object.entries(theme.semanticTokenColors ?? {})) {
    const [s, language] = selector.split(':')
    const [t, ...mods] = s.split('.')
    if ((language && language !== lang) || (t !== '*' && t !== type) || !mods.every((m) => modifiers.includes(m))) {
      continue
    }
    const score = mods.length * 100 + (language ? 10 : 0) + (t !== '*' ? 1 : 0)
    if (!best || score >= best.score) {
      best = { score, value }
    }
  }
  if (best) {
    return typeof best.value === 'string' ? { color: best.value } : fontStyle(best.value.foreground, best.value.fontStyle)
  }

  const scopes = semanticScopes.find(([t, mods]) => t === type && mods.every((m) => modifiers.includes(m)))?.[2] ?? []
  for (const scope of scopes) {
    let matched: { length: number; foreground?: string; fontStyle?: string } | undefined
    for (const setting of theme.settings) {
      const selectors = [setting.scope ?? []].flat().flatMap((s) => s.split(','))
      for (const s of selectors.map((s) => s.trim())) {
        if (!s.includes(' ') && (scope === s || scope.startsWith(s + '.')) && (!matched || s.length >= matched.length)) {
          matched = { length: s.length, ...setting.settings }
        }
      }
    }
    if (matched?.foreground) {
      return fontStyle(matched.foreground, matched.fontStyle)
    }
  }
  return undefined
}

// fontStyle returns the style of the foreground and the font style of TextMate (e.g. "italic bold").
const fontStyle = (foreground: string | undefined, style: string | undefined): CSSProperties => {
  const s: CSSProperties = {}
  if (foreground) {
    s.color = foreground
  }
  if (style !== undefined) {
    const v = style.split(' ')
    s.fontStyle = v.includes('italic') ? 'italic' : 'normal'
    s.fontWeight = v.includes('bold') ? 'bold' : 'normal'
    s.textDecoration = [v.includes('underline') && 'underline', v.includes('strikethrough') && 'line-through'].filter(Boolean).join(' ') || 'none'
  }
  return s
}

// overlay splits the tokens at the boundaries of the ranges, and applies the style of the range to the tokens in it.
const overlay = (tokens: Token[], ranges: { start: number; end: number; style: CSSProperties }[]): Token[] => {
  if (ranges.length === 0) {
    return tokens
  }
  const res: Token[] = []
  let pos = 0
  for (const token of tokens) {
    let offset = 0
    while (offset < token.text.length) {
      const at = pos + offset
      const range = ranges.find((r) => r.start <= at && at < r.end)
      let end = token.text.length
      for (const r of ranges) {
        for (const b of [r.start, r.end]) {
          if (b > at && b - pos < end) {
            end = b - pos
          }
        }
      }
      res.push({ text: token.text.slice(offset, end), style: range ? { ...token.style, ...range.style } : token.style })
      offset = end
    }
    pos += token.text.length
  }
  return res
}
