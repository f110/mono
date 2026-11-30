import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, type ReactNode, type RefObject } from 'react'
import { useQuery } from '@connectrpc/connect-query'
import { useRouter } from '@tanstack/react-router'
import { Box, Button, IconButton, Stack, Tab, Tabs, TextField, ToggleButton, Typography } from '@mui/material'
import ChevronRightIcon from '@mui/icons-material/ChevronRight'
import CloseIcon from '@mui/icons-material/Close'
import ExpandMoreIcon from '@mui/icons-material/ExpandMore'
import { RepositoryService } from '../connect/codexel_pb.js'
import { fileLocation, parentDirs, visibleNodes, withFileLocation, type FileRevision, type TreeNode } from '../lib/fileTree.ts'
import { languageOf, tokenize } from '../lib/highlight.ts'
import { FileIcon, FolderIcon } from './FileIcon.tsx'
import { ignoreKey, isInputSubmitKey } from '../lib/keys.ts'
import { isMarkdown } from './FileDiffView.tsx'
import { Markdown } from './Markdown.tsx'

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

// FileView shows the content of the file at the revision with the syntax highlighting. Markdown is rendered while preview
// is on. scrollRef is scrolled to scrollTop after the content is loaded.
export const FileView = ({
  repoPath,
  revision,
  file,
  scrollRef,
  scrollTop,
  preview,
  onTogglePreview,
  onHistory,
}: {
  repoPath: string
  revision: string
  file: string
  scrollRef: RefObject<HTMLElement | null>
  scrollTop: number
  preview: boolean
  onTogglePreview: () => void
  onHistory: () => void
}) => {
  const { data, error } = useQuery(RepositoryService.method.getFile, { path: repoPath, revision, file }, { staleTime: Infinity })
  const lang = languageOf(file)
  const text = useMemo(() => (data ? decoder.decode(data.content) : undefined), [data])
  const lines = useMemo(() => text?.split('\n') ?? [], [text])
  const binary = useMemo(() => data?.content.slice(0, 8000).includes(0) ?? false, [data])
  const markdown = isMarkdown(file)
  useLayoutEffect(() => {
    if (data && scrollRef.current) {
      scrollRef.current.scrollTop = scrollTop
    }
  }, [data, scrollRef, scrollTop])

  return (
    <Box sx={{ p: 2 }}>
      <Stack direction="row" spacing={1} sx={{ alignItems: 'center', mb: 1 }}>
        <Typography variant="body2" sx={{ fontFamily: 'monospace', flex: 1 }}>
          {file}
        </Typography>
        {markdown && (
          <ToggleButton size="small" value="preview" selected={preview} onChange={onTogglePreview} title="m" sx={{ py: 0.25 }}>
            Preview
          </ToggleButton>
        )}
        <Button size="small" onClick={onHistory}>
          History
        </Button>
      </Stack>
      {error && <Typography color="error">{error.message}</Typography>}
      {binary ? (
        <Typography color="text.secondary">Binary file</Typography>
      ) : markdown && preview ? (
        <Box className="markdown-body" sx={{ '& pre': { overflowX: 'auto' }, '& img': { maxWidth: '100%' } }}>
          {text !== undefined && <Markdown text={text} />}
        </Box>
      ) : (
        <Box sx={{ fontFamily: 'monospace', fontSize: 12, lineHeight: 1.5, border: 1, borderColor: 'divider', borderRadius: 1, overflowX: 'auto' }}>
          {lines.map((l, i) => (
            <Stack key={i} direction="row">
              <Box component="span" sx={{ width: 48, flexShrink: 0, textAlign: 'right', pr: 1, color: 'text.disabled', userSelect: 'none' }}>
                {i + 1}
              </Box>
              <Box component="span" sx={{ whiteSpace: 'pre' }}>
                {tokenize(l, lang).map((t, j) => (
                  <span key={j} className={t.className}>
                    {t.text}
                  </span>
                ))}
              </Box>
            </Stack>
          ))}
        </Box>
      )}
    </Box>
  )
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
// time the file is shown to restore scrollTop.
type ActiveFile = { file: string; commitId: string; scrollTop: number; seq: number }

// OpenRequest asks the file browser to open the file. seq changes every time the file is requested.
export type OpenRequest = { file: string; seq: number }

// FileBrowser is the parts of the file browser placed in the repository: the sidebar of the file tree, the tabs of the
// opened files and the content of the active file.
export type FileBrowser = { tree: ReactNode; tabs: ReactNode; content: ReactNode }

// useFileBrowser returns the file browser of the revision. Opening the file pushes the position to the history, so the
// browser back returns to the file and the scroll position opened before. onRestore is called with the revision of the
// position restored by the browser back and forward. The keys are handled only while it is not hidden, and the tabs and
// the preview of Markdown are kept while it is hidden. Markdown is previewed by default, and m toggles it to the source.
// request opens the file every time its seq changes. Nothing is shown until revision is given.
// The tree shows the files of revision while it is not hidden, and the files of workingCopy while it is hidden. The file
// selected in the tree of workingCopy is passed to onOpenWorkingCopy.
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
  onOpenWorkingCopy: (file: string) => void
  onRestore: (revision: FileRevision) => void
  onClose: () => void
  onHistory: (file: string) => void
}): FileBrowser => {
  const { history } = useRouter()
  const initial = useMemo(() => fileLocation(history.location.state, repoPath), [history, repoPath])
  const [tabs, setTabs] = useState<string[]>(() => (initial ? [initial.file] : []))
  const [active, setActive] = useState<ActiveFile | undefined>(() =>
    initial ? { file: initial.file, commitId: initial.revision.commitId, scrollTop: initial.scrollTop, seq: 0 } : undefined,
  )
  const [selectedPath, setSelectedPath] = useState<string | undefined>(initial?.file)
  const [preview, setPreview] = useState(true)
  const treeRevision = hidden ? workingCopy : revision
  const { nodes, filter, setFilter, toggle, expand } = useFileTree(repoPath, treeRevision?.commitId, initial ? parentDirs(initial.file) : [])
  const filterRef = useRef<HTMLInputElement>(null)
  const contentRef = useRef<HTMLDivElement>(null)
  const scrolls = useRef(new Map<string, number>())
  const seq = useRef(1)
  const requested = useRef<number>(undefined)
  const selected = Math.max(
    0,
    nodes.findIndex((n) => n.path === selectedPath),
  )

  // show shows the file in the tab and the tree, and scrolls to scrollTop.
  const show = useCallback(
    (file: string, commitId: string, scrollTop: number) => {
      setTabs((t) => (t.includes(file) ? t : [...t, file]))
      expand(parentDirs(file))
      setSelectedPath(file)
      setActive({ file, commitId, scrollTop, seq: seq.current++ })
    },
    [expand],
  )

  // open shows the file and pushes the position to the history. The position of the file shown before is kept in the
  // current entry of the history. Opening the file shown at another revision replaces the revision of the current entry.
  const open = useCallback(
    (file: string) => {
      if (!revision || (active?.file === file && active.commitId === revision.commitId)) {
        return
      }
      const scrollTop = scrolls.current.get(file) ?? 0
      const { href, state } = history.location
      if (active && active.file !== file) {
        history.replace(href, withFileLocation(state, { repoPath, revision, file: active.file, scrollTop: scrolls.current.get(active.file) ?? 0 }))
        history.flush()
        history.push(href, withFileLocation({}, { repoPath, revision, file, scrollTop }))
      } else {
        history.replace(href, withFileLocation(state, { repoPath, revision, file, scrollTop }))
      }
      show(file, revision.commitId, scrollTop)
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

  useEffect(() => {
    if (request && request.seq !== requested.current) {
      requested.current = request.seq
      open(request.file)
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
          show(l.file, l.revision.commitId, l.scrollTop)
        }
      }),
    [history, repoPath, onRestore, show],
  )

  useEffect(() => {
    if (!hidden) {
      setActive((a) => a && { ...a, scrollTop: scrolls.current.get(a.file) ?? a.scrollTop, seq: seq.current++ })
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
  }, [hidden, nodes, selected, toggle, tabs, active, open, close, onClose])

  const tree = treeRevision && (
    <Box sx={{ width: 280, flexShrink: 0, overflow: 'auto', borderRight: 1, borderColor: 'divider' }}>
      <Typography variant="body2" color="text.secondary" sx={{ px: 1, pt: 1 }}>
        Files at{' '}
        <Box component="span" sx={{ fontFamily: 'monospace', fontWeight: 'bold' }}>
          {treeRevision.changeId.slice(0, 8)}
        </Box>
      </Typography>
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
    <Tabs value={active?.file ?? false} onChange={(_, v) => open(v)} variant="scrollable" sx={{ borderBottom: 1, borderColor: 'divider' }}>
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
  )

  const content = (
    <Box
      ref={contentRef}
      onScroll={(e) => {
        if (active && !hidden) {
          scrolls.current.set(active.file, e.currentTarget.scrollTop)
        }
      }}
      sx={{ flex: 1, minHeight: 0, overflow: 'auto' }}
    >
      {revision && active ? (
        <FileView
          key={`${revision.commitId}:${active.file}:${active.seq}`}
          repoPath={repoPath}
          revision={revision.commitId}
          file={active.file}
          scrollRef={contentRef}
          scrollTop={active.scrollTop}
          preview={preview}
          onTogglePreview={() => setPreview((p) => !p)}
          onHistory={() => onHistory(active.file)}
        />
      ) : (
        <Typography color="text.secondary" sx={{ p: 2 }}>
          Select the file from the tree
        </Typography>
      )}
    </Box>
  )

  return { tree, tabs: tabBar, content }
}
