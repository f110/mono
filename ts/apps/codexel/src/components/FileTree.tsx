import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, type ReactNode, type RefObject } from 'react'
import { useQuery } from '@connectrpc/connect-query'
import { useRouter } from '@tanstack/react-router'
import {
  Box,
  Button,
  Dialog,
  IconButton,
  List,
  ListItemButton,
  Popover,
  Stack,
  Tab,
  Tabs,
  TextField,
  ToggleButton,
  Typography,
  type PopoverPosition,
} from '@mui/material'
import ChevronRightIcon from '@mui/icons-material/ChevronRight'
import CloseIcon from '@mui/icons-material/Close'
import ExpandMoreIcon from '@mui/icons-material/ExpandMore'
import SearchIcon from '@mui/icons-material/Search'
import { LocationKind, RepositoryService, type DocumentSymbol, type SearchMatch, type SourceLocation } from '../connect/codexel_pb.js'
import { imageType, isMarkdown, isSvg } from '../lib/file.ts'
import {
  fileBrowserState,
  fileLocation,
  isLibraryFile,
  parentDirs,
  saveFileBrowserState,
  visibleNodes,
  withFileLocation,
  type FileRevision,
  type TreeNode,
} from '../lib/fileTree.ts'
import { useTokenizer, type Token } from '../lib/highlight.ts'
import { FileIcon, FolderIcon } from './FileIcon.tsx'
import { FileImage } from './FileImage.tsx'
import { ignoreKey, isInputSubmitKey } from '../lib/keys.ts'
import { Markdown } from './Markdown.tsx'
import { SymbolIcon } from './SymbolIcon.tsx'

// FileTreePanel shows the files of the revision. The keys are handled by the parent. filter shows the matching files
// flatly instead of the tree.
export const FileTreePanel = ({
  nodes,
  selected,
  filter,
  filterRef,
  placeholder,
  onFilterChange,
  onSelect,
}: {
  nodes: TreeNode[]
  selected: number
  filter: string
  filterRef: RefObject<HTMLInputElement | null>
  placeholder: string
  onFilterChange: (filter: string) => void
  onSelect: (index: number) => void
}) => {
  const selectedRef = useRef<HTMLDivElement>(null)
  useEffect(() => {
    selectedRef.current?.scrollIntoView({ block: 'nearest' })
  }, [selected])

  return (
    <Box sx={{ py: 0.5 }}>
      <Box sx={{ px: 1 }}>
        <TextField
          inputRef={filterRef}
          size="small"
          fullWidth
          placeholder={placeholder}
          value={filter}
          onChange={(e) => onFilterChange(e.target.value)}
          onKeyDown={(e) => {
            if (isInputSubmitKey(e.nativeEvent)) {
              filterRef.current?.blur()
            }
          }}
        />
      </Box>
      {nodes.map((n, i) => (
        <Box
          key={n.path}
          ref={i === selected ? selectedRef : undefined}
          onClick={() => onSelect(i)}
          sx={{
            display: 'flex',
            alignItems: 'center',
            gap: 0.5,
            pl: 1 + n.depth * 2,
            fontFamily: 'monospace',
            fontSize: 13,
            lineHeight: '24px',
            cursor: 'pointer',
            whiteSpace: 'nowrap',
            bgcolor: i === selected ? 'action.selected' : undefined,
            color: n.dir ? 'text.secondary' : 'text.primary',
          }}
        >
          {n.dir ? (
            <>
              {n.expanded ? <ExpandMoreIcon sx={{ fontSize: 16 }} /> : <ChevronRightIcon sx={{ fontSize: 16 }} />}
              <FolderIcon open={n.expanded} />
              {n.name}
            </>
          ) : (
            <>
              {!filter && <Box sx={{ width: 16, flexShrink: 0 }} />}
              <FileIcon path={n.path} />
              {filter ? n.path : n.name}
            </>
          )}
        </Box>
      ))}
    </Box>
  )
}

const decoder = new TextDecoder()

// structureKey is the key of the local storage which keeps whether the structure panel is open.
const structureKey = 'codexel.files.structure'

// SymbolRange is the identifier in the line. line is from 1, and start and end are the offsets in the line counted in
// UTF-16 code units.
type SymbolRange = { line: number; start: number; end: number }

// FileView shows the content of the file at the revision with the syntax highlighting. The images are shown, and Markdown
// and SVG are rendered while preview is on. scrollRef is scrolled to line if it is given, and to scrollTop otherwise after
// the content is loaded. symbol is highlighted, and the identifier clicked in the code is passed to onClickSymbol. The
// identifiers are colored by gopls if semantic is true. The History button is shown only if onHistory is given.
export const FileView = ({
  repoPath,
  revision,
  file,
  scrollRef,
  scrollTop,
  line,
  symbol,
  preview,
  onTogglePreview,
  onHistory,
  onClickSymbol,
  semantic,
}: {
  repoPath: string
  revision: string
  file: string
  scrollRef: RefObject<HTMLElement | null>
  scrollTop: number
  line?: number
  symbol?: SymbolRange
  preview: boolean
  onTogglePreview: () => void
  onHistory?: () => void
  onClickSymbol?: (symbol: SymbolRange & { name: string; position: PopoverPosition }) => void
  semantic: boolean
}) => {
  const { data, error } = useQuery(RepositoryService.method.getFile, { path: repoPath, revision, file }, { staleTime: Infinity })
  const semanticTokens = useQuery(
    RepositoryService.method.getSemanticTokens,
    { path: repoPath, revision, file },
    { enabled: semantic, staleTime: Infinity, retry: false },
  )
  const tokenize = useTokenizer(file)
  const text = useMemo(() => (data ? decoder.decode(data.content) : undefined), [data])
  const lines = useMemo(() => text?.split('\n') ?? [], [text])
  const binary = useMemo(() => data?.content.slice(0, 8000).includes(0) ?? false, [data])
  const tokens = useMemo(
    () => (text !== undefined && !binary ? tokenize(text, semanticTokens.data?.tokens) : []),
    [text, binary, tokenize, semanticTokens.data],
  )
  const previewable = isMarkdown(file) || isSvg(file)
  const showImage = imageType(file) !== undefined && (binary || (previewable && preview))
  const codeRef = useRef<HTMLDivElement>(null)
  const restored = useRef<number>(undefined)
  const restoreScroll = useCallback(() => {
    if (scrollRef.current) {
      scrollRef.current.scrollTop = scrollTop
      restored.current = scrollRef.current.scrollTop
    }
  }, [scrollRef, scrollTop])
  useLayoutEffect(() => {
    if (!data) {
      return
    }
    const target = line !== undefined ? codeRef.current?.children[line - 1] : undefined
    if (target) {
      target.scrollIntoView({ block: 'center' })
    } else {
      restoreScroll()
    }
  }, [data, restoreScroll, line])

  // The position can be out of the content until the images are loaded, so it is restored again unless the user scrolled.
  const onImageLoad = () => {
    if (restored.current !== undefined && scrollRef.current?.scrollTop === restored.current) {
      restoreScroll()
    }
  }

  return (
    <Box sx={{ p: 2, overflowAnchor: 'none' }} onLoadCapture={onImageLoad}>
      <Stack direction="row" spacing={1} sx={{ alignItems: 'center', mb: 1 }}>
        <Typography variant="body2" sx={{ fontFamily: 'monospace', flex: 1 }}>
          {file}
        </Typography>
        {previewable && (
          <ToggleButton size="small" value="preview" selected={preview} onChange={onTogglePreview} title="m" sx={{ py: 0.25 }}>
            Preview
          </ToggleButton>
        )}
        {onHistory && (
          <Button size="small" onClick={onHistory}>
            History
          </Button>
        )}
      </Stack>
      {error && <Typography color="error">{error.message}</Typography>}
      {showImage ? (
        <Box sx={{ '& img': { display: 'block', border: 1, borderColor: 'divider' } }}>
          <FileImage repoPath={repoPath} revision={revision} file={file} />
        </Box>
      ) : binary ? (
        <Typography color="text.secondary">Binary file</Typography>
      ) : previewable && preview ? (
        <Box className="markdown-body" sx={{ '& pre': { overflowX: 'auto' }, '& img': { maxWidth: '100%' } }}>
          {text !== undefined && <Markdown text={text} source={{ repoPath, revision, file }} />}
        </Box>
      ) : (
        <Box
          ref={codeRef}
          sx={{ fontFamily: 'monospace', fontSize: 12, lineHeight: 1.5, border: 1, borderColor: 'divider', borderRadius: 1, overflowX: 'auto' }}
        >
          {lines.map((l, i) => (
            <Stack key={i} direction="row" sx={{ bgcolor: i + 1 === line ? 'action.selected' : undefined }}>
              <Box component="span" sx={{ width: 48, flexShrink: 0, textAlign: 'right', pr: 1, color: 'text.disabled', userSelect: 'none' }}>
                {i + 1}
              </Box>
              <Box
                component="span"
                sx={{ whiteSpace: 'pre' }}
                onClick={(e) => {
                  if (!onClickSymbol || !window.getSelection()?.isCollapsed) {
                    return
                  }
                  const offset = caretOffset(e.currentTarget, e.clientX, e.clientY)
                  const r = offset !== undefined ? identifierAt(l, offset) : undefined
                  if (r) {
                    onClickSymbol({ line: i + 1, ...r, name: l.slice(r.start, r.end), position: { top: e.clientY, left: e.clientX } })
                  }
                }}
              >
                {markRange(tokens[i] ?? [{ text: l }], symbol?.line === i + 1 ? symbol : undefined).map((t, j) =>
                  t.marked ? (
                    <Box key={j} component="span" style={t.style} sx={{ bgcolor: 'action.focus' }}>
                      {t.text}
                    </Box>
                  ) : (
                    <span key={j} style={t.style}>
                      {t.text}
                    </span>
                  ),
                )}
              </Box>
            </Stack>
          ))}
        </Box>
      )}
    </Box>
  )
}

// markRange splits the tokens at the range and marks the tokens in it.
const markRange = (tokens: Token[], range: { start: number; end: number } | undefined): (Token & { marked?: boolean })[] => {
  if (!range) {
    return tokens
  }
  const marked: (Token & { marked?: boolean })[] = []
  let pos = 0
  for (const t of tokens) {
    const start = pos
    pos += t.text.length
    const from = Math.max(start, range.start) - start
    const to = Math.min(pos, range.end) - start
    if (from >= to) {
      marked.push(t)
      continue
    }
    if (from > 0) marked.push({ ...t, text: t.text.slice(0, from) })
    marked.push({ ...t, text: t.text.slice(from, to), marked: true })
    if (to < t.text.length) marked.push({ ...t, text: t.text.slice(to) })
  }
  return marked
}

// caretOffset returns the offset in the text of el of the caret at the point.
const caretOffset = (el: HTMLElement, x: number, y: number): number | undefined => {
  let node: Node | undefined
  let offset = 0
  if (typeof document.caretPositionFromPoint === 'function') {
    const p = document.caretPositionFromPoint(x, y)
    node = p?.offsetNode
    offset = p?.offset ?? 0
  } else {
    const r = document.caretRangeFromPoint(x, y)
    node = r?.startContainer
    offset = r?.startOffset ?? 0
  }
  if (!node || !el.contains(node)) {
    return undefined
  }
  const range = document.createRange()
  range.setStart(el, 0)
  range.setEnd(node, offset)
  return range.toString().length
}

const identifierChar = /[\p{L}\p{N}_]/u

// identifierAt returns the range of the identifier at the caret offset in the text. The caret is between the
// characters, so the identifier on either side is returned.
const identifierAt = (text: string, offset: number): { start: number; end: number } | undefined => {
  let start = offset
  let end = offset
  while (start > 0 && identifierChar.test(text[start - 1])) start--
  while (end < text.length && identifierChar.test(text[end])) end++
  if (start === end || /\p{N}/u.test(text[start])) {
    return undefined
  }
  return { start, end }
}

// SelectedSymbol is the identifier clicked in the file at the revision. position is the point clicked in the viewport.
type SelectedSymbol = SymbolRange & { file: string; commitId: string; name: string; position: PopoverPosition }

const locationKinds = [
  { kind: LocationKind.DEFINITION, label: 'Definition' },
  { kind: LocationKind.REFERENCE, label: 'References' },
  { kind: LocationKind.IMPLEMENTATION, label: 'Implementations' },
]

// SymbolMenu shows the definitions, the references and the implementations of the symbol over the content at the point
// clicked. The code navigation is available only while navigable is true because gopls analyzes the files of the working
// copy.
const SymbolMenu = ({
  repoPath,
  symbol,
  navigable,
  onJump,
  onClose,
}: {
  repoPath: string
  symbol: SelectedSymbol
  navigable: boolean
  onJump: (location: SourceLocation) => void
  onClose: () => void
}) => (
  <Popover
    open
    anchorReference="anchorPosition"
    anchorPosition={symbol.position}
    onClose={onClose}
    slotProps={{ paper: { sx: { width: 400, maxHeight: '60vh' } } }}
  >
    <Stack direction="row" sx={{ alignItems: 'center', px: 1, pt: 1 }}>
      <Typography variant="body2" sx={{ fontFamily: 'monospace', fontWeight: 'bold', flex: 1 }}>
        {symbol.name}
      </Typography>
      <IconButton size="small" onClick={onClose}>
        <CloseIcon fontSize="small" />
      </IconButton>
    </Stack>
    {navigable ? (
      locationKinds.map((k) => <LocationList key={k.kind} repoPath={repoPath} symbol={symbol} kind={k.kind} label={k.label} onJump={onJump} />)
    ) : (
      <Typography variant="body2" color="text.secondary" sx={{ p: 1 }}>
        The code navigation is available only at the working copy (@). Open the file from the tree of @.
      </Typography>
    )}
  </Popover>
)

const LocationList = ({
  repoPath,
  symbol,
  kind,
  label,
  onJump,
}: {
  repoPath: string
  symbol: SelectedSymbol
  kind: LocationKind
  label: string
  onJump: (location: SourceLocation) => void
}) => {
  const { data, error } = useQuery(
    RepositoryService.method.findLocations,
    { path: repoPath, revision: symbol.commitId, file: symbol.file, line: symbol.line, character: symbol.start, kind },
    { staleTime: Infinity, retry: false },
  )
  return (
    <Box sx={{ py: 1 }}>
      <Typography variant="body2" color="text.secondary" sx={{ px: 1, fontWeight: 'bold' }}>
        {label}
        {data && ` (${data.locations.length})`}
      </Typography>
      {error ? (
        <Typography variant="body2" color="error" sx={{ px: 1 }}>
          {error.message}
        </Typography>
      ) : !data ? (
        <Typography variant="body2" color="text.secondary" sx={{ px: 1 }}>
          Loading...
        </Typography>
      ) : data.locations.length === 0 ? (
        <Typography variant="body2" color="text.secondary" sx={{ px: 1 }}>
          Not found
        </Typography>
      ) : (
        data.locations.map((l, i) => (
          <Box key={i} onClick={() => onJump(l)} sx={{ px: 1, py: 0.5, cursor: 'pointer', '&:hover': { bgcolor: 'action.hover' } }}>
            <Typography variant="caption" color="text.secondary" sx={{ fontFamily: 'monospace' }}>
              {l.file}:{l.line}
            </Typography>
            <Box sx={{ fontFamily: 'monospace', fontSize: 12, whiteSpace: 'pre', overflow: 'hidden', textOverflow: 'ellipsis' }}>
              {l.text.slice(0, l.startCharacter).trimStart()}
              <b>{l.text.slice(l.startCharacter, l.endCharacter)}</b>
              {l.text.slice(l.endCharacter)}
            </Box>
          </Box>
        ))
      )}
    </Box>
  )
}

// StructurePanel shows the symbols declared in the Go file grouped by the kind and sorted by the name in each group.
// The methods are shown under the type of the receiver, and the symbols which have the children can be folded. The line
// of the symbol clicked is passed to onJump. The symbols are available only while navigable is true because gopls
// analyzes the files of the working copy.
const StructurePanel = ({
  repoPath,
  revision,
  file,
  navigable,
  onJump,
}: {
  repoPath: string
  revision: string
  file: string
  navigable: boolean
  onJump: (line: number) => void
}) => {
  const go = file.endsWith('.go')
  const { data, error } = useQuery(
    RepositoryService.method.getDocumentSymbols,
    { path: repoPath, revision, file },
    { enabled: go && navigable, staleTime: Infinity, retry: false },
  )
  const [folded, setFolded] = useState<Set<string>>(() => new Set())
  const toggle = (key: string) =>
    setFolded((s) => {
      const next = new Set(s)
      if (next.has(key)) next.delete(key)
      else next.add(key)
      return next
    })

  const rows = (symbols: DocumentSymbol[], depth: number, parent: string): ReactNode[] =>
    symbols.flatMap((s) => {
      const key = `${parent}/${s.name}`
      const foldable = s.children.length > 0
      return [
        <Box
          key={key}
          onClick={() => onJump(s.line)}
          sx={{
            display: 'flex',
            alignItems: 'center',
            gap: 0.5,
            pl: 1 + depth * 2,
            fontFamily: 'monospace',
            fontSize: 13,
            lineHeight: '24px',
            cursor: 'pointer',
            whiteSpace: 'nowrap',
            '&:hover': { bgcolor: 'action.hover' },
          }}
        >
          {foldable ? (
            <IconButton
              size="small"
              sx={{ p: 0 }}
              onClick={(e) => {
                e.stopPropagation()
                toggle(key)
              }}
            >
              {folded.has(key) ? <ChevronRightIcon sx={{ fontSize: 16 }} /> : <ExpandMoreIcon sx={{ fontSize: 16 }} />}
            </IconButton>
          ) : (
            <Box sx={{ width: 16, flexShrink: 0 }} />
          )}
          <SymbolIcon kind={s.kind} />
          {s.name}
        </Box>,
        ...(foldable && !folded.has(key) ? rows(s.children, depth + 1, key) : []),
      ]
    })

  return (
    <Box sx={{ width: 280, flexShrink: 0, overflow: 'auto', borderLeft: 1, borderColor: 'divider', py: 0.5 }}>
      <Typography variant="body2" color="text.secondary" sx={{ px: 1, pb: 0.5 }}>
        Structure
      </Typography>
      {!go ? (
        <Typography variant="body2" color="text.secondary" sx={{ px: 1 }}>
          The structure is available only for the Go files.
        </Typography>
      ) : !navigable ? (
        <Typography variant="body2" color="text.secondary" sx={{ px: 1 }}>
          The structure is available only at the working copy (@). Open the file from the tree of @.
        </Typography>
      ) : error ? (
        <Typography variant="body2" color="error" sx={{ px: 1 }}>
          {error.message}
        </Typography>
      ) : !data ? (
        <Typography variant="body2" color="text.secondary" sx={{ px: 1 }}>
          Loading...
        </Typography>
      ) : (
        rows(data.symbols, 0, '')
      )}
    </Box>
  )
}

// FileSearchDialog searches the content of the files at the revision. The pattern is searched by Enter as the substring,
// or as the regular expression while regex is on. ↑/↓ moves and Enter opens the line passed to onOpen.
const FileSearchDialog = ({
  repoPath,
  revision,
  onOpen,
  onClose,
}: {
  repoPath: string
  revision: FileRevision
  onOpen: (file: string, line: number) => void
  onClose: () => void
}) => {
  const [pattern, setPattern] = useState('')
  const [regex, setRegex] = useState(false)
  const [query, setQuery] = useState<{ pattern: string; regex: boolean }>()
  const [selected, setSelected] = useState(0)
  const { data, error, isFetching } = useQuery(
    RepositoryService.method.searchFiles,
    { path: repoPath, revision: revision.commitId, pattern: query?.pattern ?? '', regex: query?.regex ?? false },
    { enabled: query !== undefined, staleTime: Infinity, retry: false },
  )
  const matches = data?.matches ?? []
  const listRef = useRef<HTMLUListElement>(null)

  useEffect(() => listRef.current?.children[selected]?.scrollIntoView({ block: 'nearest' }), [selected])

  const open = (m: SearchMatch | undefined) => {
    if (!m) return
    onClose()
    onOpen(m.file, m.line)
  }

  return (
    <Dialog open onClose={onClose} fullWidth maxWidth="md" slotProps={{ paper: { sx: { alignSelf: 'flex-start', mt: 10 } } }}>
      <Stack direction="row" spacing={1} sx={{ alignItems: 'center', p: 1 }}>
        <TextField
          autoFocus
          fullWidth
          size="small"
          placeholder={`Search the files at ${revision.changeId.slice(0, 8)}`}
          value={pattern}
          onChange={(e) => setPattern(e.target.value)}
          onKeyDown={(e) => {
            if (e.key === 'ArrowDown') {
              e.preventDefault()
              setSelected(Math.min(selected + 1, matches.length - 1))
            } else if (e.key === 'ArrowUp') {
              e.preventDefault()
              setSelected(Math.max(selected - 1, 0))
            } else if (isInputSubmitKey(e.nativeEvent)) {
              e.preventDefault()
              if (query?.pattern === pattern && query.regex === regex) {
                open(matches[selected])
              } else if (pattern !== '') {
                setQuery({ pattern, regex })
                setSelected(0)
              }
            }
          }}
          sx={{ '& input': { fontFamily: 'monospace' } }}
        />
        <ToggleButton size="small" value="regex" selected={regex} onChange={() => setRegex((r) => !r)} title="Regular expression" sx={{ py: 0.5 }}>
          <Box component="span" sx={{ fontFamily: 'monospace' }}>
            .*
          </Box>
        </ToggleButton>
      </Stack>
      {error ? (
        <Typography variant="body2" color="error" sx={{ px: 2, pb: 2 }}>
          {error.message}
        </Typography>
      ) : isFetching ? (
        <Typography variant="body2" color="text.secondary" sx={{ px: 2, pb: 2 }}>
          Searching...
        </Typography>
      ) : (
        data && (
          <>
            <Typography variant="caption" color="text.secondary" sx={{ px: 2 }}>
              {data.truncated ? `Showing the first ${matches.length} lines` : `${matches.length} lines`}
            </Typography>
            <List ref={listRef} dense sx={{ maxHeight: '60vh', overflow: 'auto' }}>
              {matches.map((m, i) => (
                <ListItemButton key={`${m.file}:${m.line}`} selected={i === selected} onClick={() => open(m)} sx={{ display: 'block' }}>
                  <Typography variant="caption" color="text.secondary" sx={{ fontFamily: 'monospace' }}>
                    {m.file}:{m.line}
                  </Typography>
                  <MatchedLine text={m.text} range={matchRange(m.text, query?.pattern ?? '', query?.regex ?? false)} />
                </ListItemButton>
              ))}
            </List>
          </>
        )
      )}
    </Dialog>
  )
}

// MatchedLine shows the line of the search result with the matched range in bold.
const MatchedLine = ({ text, range }: { text: string; range?: { start: number; end: number } }) => (
  <Box sx={{ fontFamily: 'monospace', fontSize: 12, whiteSpace: 'pre', overflow: 'hidden', textOverflow: 'ellipsis' }}>
    {range ? (
      <>
        {text.slice(0, range.start).trimStart()}
        <b>{text.slice(range.start, range.end)}</b>
        {text.slice(range.end)}
      </>
    ) : (
      text.trimStart()
    )}
  </Box>
)

// matchRange returns the first range of the line matching the pattern. The regular expression of jj is the syntax of
// Rust, so the range is not found if JavaScript can not parse it.
const matchRange = (text: string, pattern: string, regex: boolean) => {
  if (pattern === '') {
    return undefined
  }
  if (!regex) {
    const start = text.indexOf(pattern)
    return start < 0 ? undefined : { start, end: start + pattern.length }
  }
  try {
    const m = new RegExp(pattern).exec(text)
    return m && m[0] !== '' ? { start: m.index, end: m.index + m[0].length } : undefined
  } catch {
    return undefined
  }
}

// useFileTree returns the visible nodes of the file tree of the revision. filter shows the matching files flatly instead
// of the tree. toggle expands the directory if open is true, collapses it if false and flips it if undefined.
const useFileTree = (repoPath: string, commitId: string | undefined, initialExpanded: string[]) => {
  const [expanded, setExpanded] = useState<Set<string>>(() => new Set(initialExpanded))
  const [filter, setFilter] = useState('')
  const { data } = useQuery(
    RepositoryService.method.listFiles,
    { path: repoPath, revision: commitId ?? '' },
    { enabled: commitId !== undefined, staleTime: Infinity },
  )
  const nodes = useMemo(() => {
    const files = data?.files ?? []
    if (filter) {
      const f = filter.toLowerCase()
      return files.filter((p) => p.toLowerCase().includes(f)).map((p) => ({ path: p, name: p, depth: 0, dir: false, expanded: false }))
    }
    return visibleNodes(files, expanded)
  }, [data, filter, expanded])
  const toggle = useCallback(
    (path: string, open?: boolean) =>
      setExpanded((s) => {
        const next = new Set(s)
        if (open ?? !next.has(path)) next.add(path)
        else next.delete(path)
        return next
      }),
    [],
  )
  const expand = useCallback((paths: string[]) => setExpanded((s) => new Set([...s, ...paths])), [])
  return { nodes, filter, setFilter, toggle, expand }
}

// ActiveFile is the file shown in the file browser and the commit ID of the revision it is opened at. seq changes every
// time the file is shown to restore scrollTop. line is the line jumped to from the code navigation.
type ActiveFile = { file: string; commitId: string; scrollTop: number; line?: number; seq: number }

// OpenRequest asks the file browser to open the file at line. seq changes every time the file is requested.
export type OpenRequest = { file: string; line?: number; seq: number }

// FileBrowser is the parts of the file browser placed in the repository: the sidebar of the file tree, the tabs of the
// opened files, the content of the active file and the dialog of the search of the files. search opens the dialog, which
// searches the files of the same revision as the tree.
export type FileBrowser = { tree: ReactNode; tabs: ReactNode; content: ReactNode; searchDialog: ReactNode; search: () => void }

// useFileBrowser returns the file browser of the revision. Opening the file pushes the position to the history, so the
// browser back returns to the file and the scroll position opened before. onRestore is called with the revision of the
// position restored by the browser back and forward. The keys are handled only while it is not hidden, and the tabs and
// the preview are kept while it is hidden. Markdown and SVG are previewed by default, and m toggles them to the source.
// request opens the file every time its seq changes. Nothing is shown until revision is given.
// The tree shows the files of revision while it is not hidden, and the files of workingCopy while it is hidden. The file
// selected in the tree of workingCopy is passed to onOpenWorkingCopy. The revision, the tabs, the active file and the
// scroll positions are kept by saveFileBrowserState and restored when the repository is shown again.
export const useFileBrowser = ({
  repoPath,
  revision,
  workingCopy,
  hidden,
  request,
  onOpenWorkingCopy,
  onRestore,
  onClose,
  onHistory,
}: {
  repoPath: string
  revision?: FileRevision
  workingCopy?: FileRevision
  hidden: boolean
  request?: OpenRequest
  onOpenWorkingCopy: (file: string, line?: number) => void
  onRestore: (revision: FileRevision) => void
  onClose: () => void
  onHistory: (file: string) => void
}): FileBrowser => {
  const { history } = useRouter()
  const initial = useMemo(() => fileLocation(history.location.state, repoPath), [history, repoPath])
  const saved = useMemo(() => fileBrowserState(repoPath), [repoPath])
  const [tabs, setTabs] = useState<string[]>(() => {
    const t = saved?.tabs ?? []
    return initial && !t.includes(initial.file) ? [...t, initial.file] : t
  })
  const [active, setActive] = useState<ActiveFile | undefined>(() => {
    if (initial) {
      return { file: initial.file, commitId: initial.revision.commitId, scrollTop: initial.scrollTop, line: initial.line, seq: 0 }
    }
    return saved?.file ? { file: saved.file, commitId: saved.revision.commitId, scrollTop: saved.scrolls.get(saved.file) ?? 0, seq: 0 } : undefined
  })
  const [selectedPath, setSelectedPath] = useState<string | undefined>(active?.file)
  const [preview, setPreview] = useState(true)
  const [symbol, setSymbol] = useState<SelectedSymbol>()
  const [searching, setSearching] = useState(false)
  const [structure, setStructure] = useState(() => localStorage.getItem(structureKey) === 'true')
  const toggleStructure = useCallback(
    () =>
      setStructure((s) => {
        localStorage.setItem(structureKey, String(!s))
        return !s
      }),
    [],
  )
  const search = useCallback(() => setSearching(true), [])
  const treeRevision = hidden ? workingCopy : revision
  const { nodes, filter, setFilter, toggle, expand } = useFileTree(repoPath, treeRevision?.commitId, active ? parentDirs(active.file) : [])
  const filterRef = useRef<HTMLInputElement>(null)
  const contentRef = useRef<HTMLDivElement>(null)
  const scrolls = useRef(saved?.scrolls ?? new Map<string, number>())
  const seq = useRef(1)
  const requested = useRef<number>(undefined)
  const selected = Math.max(
    0,
    nodes.findIndex((n) => n.path === selectedPath),
  )

  // show shows the file in the tab and the tree, and scrolls to line if it is given and to scrollTop otherwise.
  const show = useCallback(
    (file: string, commitId: string, scrollTop: number, line?: number) => {
      setTabs((t) => (t.includes(file) ? t : [...t, file]))
      expand(parentDirs(file))
      setSelectedPath(file)
      setActive({ file, commitId, scrollTop, line, seq: seq.current++ })
      setSymbol(undefined)
    },
    [expand],
  )

  // open shows the file and pushes the position to the history. The position of the file shown before is kept in the
  // current entry of the history. Opening the file shown at another revision replaces the revision of the current entry.
  // Jumping to line pushes the position even in the same file so that the browser back returns to the position before.
  const open = useCallback(
    (file: string, line?: number) => {
      if (!revision || (line === undefined && active?.file === file && active.commitId === revision.commitId)) {
        return
      }
      const scrollTop = line === undefined ? (scrolls.current.get(file) ?? 0) : 0
      const { href, state } = history.location
      if (active && (active.file !== file || line !== undefined)) {
        history.replace(href, withFileLocation(state, { repoPath, revision, file: active.file, scrollTop: scrolls.current.get(active.file) ?? 0 }))
        history.flush()
        history.push(href, withFileLocation({}, { repoPath, revision, file, scrollTop, line }))
      } else {
        history.replace(href, withFileLocation(state, { repoPath, revision, file, scrollTop }))
      }
      show(file, revision.commitId, scrollTop, line)
    },
    [active, history, repoPath, revision, show],
  )

  const close = useCallback(
    (file: string) => {
      const rest = tabs.filter((t) => t !== file)
      setTabs(rest)
      if (active?.file !== file) {
        return
      }
      const next = rest[Math.min(tabs.indexOf(file), rest.length - 1)]
      if (next) {
        open(next)
      } else {
        setActive(undefined)
      }
    },
    [tabs, active, open],
  )

  const closeAll = useCallback(() => {
    setTabs([])
    setActive(undefined)
    setSymbol(undefined)
  }, [])

  useEffect(() => {
    if (revision) {
      saveFileBrowserState(repoPath, { revision, tabs, file: active?.file, scrolls: scrolls.current })
    }
  }, [repoPath, revision, tabs, active])

  // The active file is shown at the current scroll position when the revision changes, e.g. it is rewritten.
  const commitId = revision?.commitId
  useEffect(() => {
    setActive((a) =>
      a && commitId && a.commitId !== commitId ? { ...a, commitId, scrollTop: scrolls.current.get(a.file) ?? a.scrollTop, line: undefined } : a,
    )
  }, [commitId])

  useEffect(() => {
    if (request && request.seq !== requested.current) {
      requested.current = request.seq
      open(request.file, request.line)
    }
  }, [request, open])

  useEffect(
    () =>
      history.subscribe(({ location, action }) => {
        if (action.type === 'PUSH' || action.type === 'REPLACE') {
          return
        }
        const l = fileLocation(location.state, repoPath)
        if (l) {
          onRestore(l.revision)
          show(l.file, l.revision.commitId, l.scrollTop, l.line)
        }
      }),
    [history, repoPath, onRestore, show],
  )

  useEffect(() => {
    if (!hidden) {
      setActive((a) => a && { ...a, scrollTop: scrolls.current.get(a.file) ?? a.scrollTop, line: undefined, seq: seq.current++ })
    } else {
      setSymbol(undefined)
    }
  }, [hidden])

  useEffect(() => {
    if (hidden) {
      return
    }
    const onKeyDown = (e: KeyboardEvent) => {
      if (ignoreKey(e)) {
        return
      }
      const node = nodes[selected]
      const tab = active ? tabs.indexOf(active.file) : -1
      switch (e.key) {
        case 'j':
        case 'ArrowDown':
          setSelectedPath(nodes[Math.min(selected + 1, nodes.length - 1)]?.path)
          break
        case 'k':
        case 'ArrowUp':
          setSelectedPath(nodes[Math.max(selected - 1, 0)]?.path)
          break
        case 'l':
          if (node?.dir) toggle(node.path, true)
          break
        case 'h':
          if (node?.dir) toggle(node.path, false)
          break
        case 'Enter':
          if (node?.dir) toggle(node.path)
          else if (node) open(node.path)
          break
        case 'H':
          if (tab > 0) open(tabs[tab - 1])
          break
        case 'L':
          if (tab >= 0 && tab < tabs.length - 1) open(tabs[tab + 1])
          break
        case 'x':
          if (active) close(active.file)
          break
        case 'm':
          setPreview((p) => !p)
          break
        case 's':
          setSearching(true)
          break
        case 'S':
          toggleStructure()
          break
        case '/':
          filterRef.current?.focus()
          break
        case '1':
        case 'Escape':
          onClose()
          break
        default:
          return
      }
      e.preventDefault()
    }
    window.addEventListener('keydown', onKeyDown)
    return () => window.removeEventListener('keydown', onKeyDown)
  }, [hidden, nodes, selected, toggle, tabs, active, open, close, onClose, toggleStructure])

  const tree = treeRevision && (
    <Box sx={{ width: 280, flexShrink: 0, overflow: 'auto', borderRight: 1, borderColor: 'divider' }}>
      <Stack direction="row" sx={{ alignItems: 'center', px: 1, pt: 1 }}>
        <Typography variant="body2" color="text.secondary" sx={{ flex: 1 }}>
          Files at{' '}
          <Box component="span" sx={{ fontFamily: 'monospace', fontWeight: 'bold' }}>
            {treeRevision.changeId.slice(0, 8)}
          </Box>
        </Typography>
        <IconButton size="small" sx={{ p: 0 }} title={hidden ? 'Search the files' : 'Search the files (s)'} onClick={() => setSearching(true)}>
          <SearchIcon fontSize="small" />
        </IconButton>
      </Stack>
      <FileTreePanel
        nodes={nodes}
        selected={hidden ? -1 : selected}
        filter={filter}
        filterRef={filterRef}
        placeholder={hidden ? 'Filter' : 'Filter (/ to focus)'}
        onFilterChange={(f) => {
          setFilter(f)
          setSelectedPath(undefined)
        }}
        onSelect={(i) => {
          const n = nodes[i]
          setSelectedPath(n.path)
          if (n.dir) {
            toggle(n.path)
          } else if (hidden) {
            onOpenWorkingCopy(n.path)
          } else {
            open(n.path)
          }
        }}
      />
    </Box>
  )

  const tabBar = tabs.length > 0 && (
    <Stack direction="row" sx={{ alignItems: 'center', borderBottom: 1, borderColor: 'divider' }}>
      <Tabs value={active?.file ?? false} onChange={(_, v) => open(v)} variant="scrollable" sx={{ flex: 1 }}>
        {tabs.map((t) => (
          <Tab
            key={t}
            value={t}
            title={t}
            sx={{ fontFamily: 'monospace' }}
            label={
              <Stack direction="row" spacing={0.5} sx={{ alignItems: 'center' }}>
                <span>{t.split('/').pop()}</span>
                <IconButton
                  component="span"
                  size="small"
                  sx={{ p: 0 }}
                  onClick={(e) => {
                    e.stopPropagation()
                    close(t)
                  }}
                >
                  <CloseIcon fontSize="inherit" />
                </IconButton>
              </Stack>
            }
          />
        ))}
      </Tabs>
      <ToggleButton size="small" value="structure" selected={structure} onChange={toggleStructure} title="S" sx={{ py: 0.25, ml: 1, flexShrink: 0 }}>
        Structure
      </ToggleButton>
      <Button size="small" sx={{ mx: 1, flexShrink: 0 }} onClick={closeAll}>
        Close all
      </Button>
    </Stack>
  )

  const content = (
    <Stack direction="row" sx={{ flex: 1, minHeight: 0 }}>
      <Box
        ref={contentRef}
        onScroll={(e) => {
          if (active && !hidden) {
            scrolls.current.set(active.file, e.currentTarget.scrollTop)
          }
        }}
        sx={{ flex: 1, minWidth: 0, overflow: 'auto' }}
      >
        {revision && active ? (
          <FileView
            key={`${revision.commitId}:${active.file}:${active.seq}`}
            repoPath={repoPath}
            revision={revision.commitId}
            file={active.file}
            scrollRef={contentRef}
            scrollTop={active.scrollTop}
            line={active.line}
            symbol={symbol?.file === active.file && symbol.commitId === revision.commitId ? symbol : undefined}
            preview={preview}
            onTogglePreview={() => setPreview((p) => !p)}
            onHistory={isLibraryFile(active.file) ? undefined : () => onHistory(active.file)}
            onClickSymbol={active.file.endsWith('.go') ? (s) => setSymbol({ ...s, file: active.file, commitId: revision.commitId }) : undefined}
            semantic={active.file.endsWith('.go') && revision.commitId === workingCopy?.commitId}
          />
        ) : (
          <Typography color="text.secondary" sx={{ p: 2 }}>
            Select the file from the tree
          </Typography>
        )}
        {symbol && symbol.commitId === revision?.commitId && (
          <SymbolMenu
            repoPath={repoPath}
            symbol={symbol}
            navigable={symbol.commitId === workingCopy?.commitId}
            onJump={(l) => open(l.file, l.line)}
            onClose={() => setSymbol(undefined)}
          />
        )}
      </Box>
      {structure && revision && active && (
        <StructurePanel
          key={active.file}
          repoPath={repoPath}
          revision={revision.commitId}
          file={active.file}
          navigable={revision.commitId === workingCopy?.commitId}
          onJump={(line) => open(active.file, line)}
        />
      )}
    </Stack>
  )

  const searchDialog = searching && treeRevision && (
    <FileSearchDialog
      repoPath={repoPath}
      revision={treeRevision}
      onOpen={(file, line) => (hidden ? onOpenWorkingCopy(file, line) : open(file, line))}
      onClose={() => setSearching(false)}
    />
  )

  return { tree, tabs: tabBar, content, searchDialog, search }
}
