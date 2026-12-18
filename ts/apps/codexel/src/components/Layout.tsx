import { useEffect, useState } from 'react'
import { useQuery } from '@connectrpc/connect-query'
import { Alert, AppBar, Box, Button, IconButton, Menu, MenuItem, Toolbar, Tooltip, Typography } from '@mui/material'
import HelpOutlineIcon from '@mui/icons-material/HelpOutline'
import PaletteOutlinedIcon from '@mui/icons-material/PaletteOutlined'
import { Link, Outlet, useRouter } from '@tanstack/react-router'
import { SystemService } from '../connect/codexel_pb.js'
import { useRoundNotification } from '../hooks/useRoundNotification.ts'
import { selectHighlightTheme, themes, useHighlightTheme } from '../lib/highlight.ts'
import { ignoreKey, isInput } from '../lib/keys.ts'
import { ShortcutHelpDialog } from './ShortcutHelpDialog.tsx'

// screenKeys are the codes of the keys which move to the screens of the buttons of the app bar with Alt (Option). The code
// is used instead of the key because Option changes the key on macOS.
const screenKeys: Record<string, '/agents' | '/repositories' | '/reviews' | '/pull-requests'> = {
  Digit1: '/agents',
  Digit2: '/repositories',
  Digit3: '/reviews',
  Digit4: '/pull-requests',
}

export const Layout = () => {
  const { data } = useQuery(SystemService.method.getStatus, {})
  const missingBinaries = data?.missingBinaries ?? []
  const setupProblems = data?.setupProblems ?? []
  const [helpOpen, setHelpOpen] = useState(false)
  const [themeAnchor, setThemeAnchor] = useState<HTMLElement | null>(null)
  const theme = useHighlightTheme()
  const router = useRouter()
  useRoundNotification()

  // ? opens the help, Esc blurs the input without clearing it and Alt with the keys of screenKeys moves to the screen. See
  // docs/ui-conventions.md. Alt with the key is ignored by the same conditions as the shortcut key except the modifier.
  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape' && !e.defaultPrevented && !e.isComposing && e.keyCode !== 229 && isInput(e.target)) {
        e.target.blur()
        return
      }
      const to = screenKeys[e.code]
      if (to && e.altKey && !e.metaKey && !e.ctrlKey && !e.shiftKey) {
        const ignored =
          e.isComposing ||
          e.keyCode === 229 ||
          e.defaultPrevented ||
          isInput(e.target) ||
          document.querySelector('[role="dialog"], [role="menu"], [role="listbox"]') !== null
        if (!ignored && router.state.location.pathname !== to) {
          e.preventDefault()
          void router.navigate({ to })
        }
        return
      }
      if (e.key === '?' && !ignoreKey(e)) {
        e.preventDefault()
        setHelpOpen(true)
      }
    }
    window.addEventListener('keydown', onKeyDown)
    return () => window.removeEventListener('keydown', onKeyDown)
  }, [router])

  return (
    <Box sx={{ display: 'flex', flexDirection: 'column', height: '100vh' }}>
      <AppBar position="static" elevation={0}>
        <Toolbar variant="dense" sx={{ gap: 2 }}>
          <Typography variant="h6" component="div">
            Codexel
          </Typography>
          <Button color="inherit" component={Link} to="/agents">
            Agents
          </Button>
          <Button color="inherit" component={Link} to="/repositories">
            Repositories
          </Button>
          <Button color="inherit" component={Link} to="/reviews">
            Reviews
          </Button>
          <Button color="inherit" component={Link} to="/pull-requests">
            Pull Requests
          </Button>
          <Box sx={{ flex: 1 }} />
          <Tooltip title="Syntax highlighting theme">
            <IconButton color="inherit" aria-label="Syntax highlighting theme" onClick={(e) => setThemeAnchor(e.currentTarget)}>
              <PaletteOutlinedIcon />
            </IconButton>
          </Tooltip>
          <Menu anchorEl={themeAnchor} open={themeAnchor !== null} onClose={() => setThemeAnchor(null)}>
            {themes.map((t) => (
              <MenuItem
                key={t.id}
                selected={t.id === theme}
                onClick={() => {
                  setThemeAnchor(null)
                  void selectHighlightTheme(t.id)
                }}
              >
                {t.displayName}
              </MenuItem>
            ))}
          </Menu>
          <Tooltip title="Keyboard shortcuts (?)">
            <IconButton color="inherit" aria-label="Keyboard shortcuts" onClick={() => setHelpOpen(true)}>
              <HelpOutlineIcon />
            </IconButton>
          </Tooltip>
        </Toolbar>
      </AppBar>
      {missingBinaries.length > 0 && (
        <Alert severity="warning" square>
          Not found in PATH: {missingBinaries.join(', ')}. Restart Codexel after installing them.
        </Alert>
      )}
      {setupProblems.length > 0 && (
        <Alert severity="warning" square>
          Not set up. Run codexel setup and restart Codexel.
          <Box component="ul" sx={{ m: 0, pl: 2 }}>
            {setupProblems.map((v) => (
              <li key={v}>{v}</li>
            ))}
          </Box>
        </Alert>
      )}
      <Box component="main" sx={{ flex: 1, minHeight: 0 }}>
        <Outlet />
      </Box>
      <ShortcutHelpDialog open={helpOpen} onClose={() => setHelpOpen(false)} />
    </Box>
  )
}
