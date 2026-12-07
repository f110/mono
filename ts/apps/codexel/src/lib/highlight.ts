import { useCallback, useEffect, useState, useSyncExternalStore, type CSSProperties } from 'react'
import { createHighlighterCore, getTokenStyleObject, type HighlighterCore, type LanguageInput } from 'shiki/core'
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

// useTokenizer returns the function which highlights the text of the file at path with the selected theme and returns
// the tokens of each line. The text is not highlighted until the grammar of the language is loaded. The constructs over
// the lines (e.g. the block comment) are recognized only within the text, so the text should be the whole file if it is
// available. The function is changed only when the grammar is loaded or the theme is changed.
export const useTokenizer = (path: string): ((text: string) => Token[][]) => {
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
    (text) => {
      if (!h || !lang) {
        return text.split('\n').map((l) => [{ text: l }])
      }
      return h.codeToTokensBase(text, { lang, theme }).map((line) =>
        line.map((t) => {
          const s = getTokenStyleObject(t)
          return {
            text: t.content,
            style: { color: s.color, fontStyle: s['font-style'], fontWeight: s['font-weight'], textDecoration: s['text-decoration'] },
          }
        }),
      )
    },
    [h, lang, theme],
  )
}
