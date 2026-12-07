import { useEffect, useState, type CSSProperties } from 'react'
import { createHighlighterCore, getTokenStyleObject, type HighlighterCore, type LanguageInput, type ThemeRegistrationRaw } from 'shiki/core'
import { createJavaScriptRegexEngine } from 'shiki/engine/javascript'
import lightPlus from 'shiki/themes/light-plus.mjs'

// theme is Light+ with the function calls of Python highlighted. The grammar of Python doesn't give the scope of the
// function to the calls of the functions defined by the user, and the files of Bazel consist mostly of them.
const theme: ThemeRegistrationRaw = {
  ...lightPlus,
  tokenColors: [...(lightPlus.tokenColors ?? []), { scope: 'meta.function-call.generic', settings: { foreground: '#795E26' } }],
}

// grammars are loaded when the file of the language is shown first.
const grammars = {
  go: () => import('shiki/langs/go.mjs'),
  typescript: () => import('shiki/langs/typescript.mjs'),
  tsx: () => import('shiki/langs/tsx.mjs'),
  javascript: () => import('shiki/langs/javascript.mjs'),
  jsx: () => import('shiki/langs/jsx.mjs'),
  python: () => import('shiki/langs/python.mjs'),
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

let highlighter: HighlighterCore | undefined
const created = createHighlighterCore({ engine: createJavaScriptRegexEngine(), themes: [theme] }).then((h) => (highlighter = h))
const loading = new Map<Language, Promise<void>>()

export type Token = { text: string; style?: CSSProperties }

// useTokenizer returns the function which highlights the line of the file at path. The lines are not highlighted until
// the grammar of the language is loaded. The lines are highlighted separately, so the constructs over the lines (e.g.
// the block comment) are not recognized.
export const useTokenizer = (path: string): ((text: string) => Token[]) => {
  const name = path.split('/').pop() ?? ''
  const lang: Language | undefined = fileNames[name] ?? languages[name.split('.').pop() ?? '']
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

  return (text) => {
    if (!h || !lang || text === '') {
      return [{ text }]
    }
    return h.codeToTokensBase(text, { lang, theme: theme.name })[0].map((t) => {
      const s = getTokenStyleObject(t)
      return {
        text: t.content,
        style: { color: s.color, fontStyle: s['font-style'], fontWeight: s['font-weight'], textDecoration: s['text-decoration'] },
      }
    })
  }
}
