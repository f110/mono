import { createConnectQueryKey, useMutation, useQuery } from '@connectrpc/connect-query'
import { Alert, Box, Button, Chip, List, ListItemButton, ListItemText, Stack, Typography } from '@mui/material'
import RefreshIcon from '@mui/icons-material/Refresh'
import { useQueryClient } from '@tanstack/react-query'
import { PullRequestService, PullRequestState } from '../connect/codexel_pb.js'

const stateChip: Record<PullRequestState, { label: string; color: 'default' | 'success' | 'secondary' | 'error' } | undefined> = {
  [PullRequestState.UNSPECIFIED]: undefined,
  [PullRequestState.OPEN]: { label: 'open', color: 'success' },
  [PullRequestState.DRAFT]: { label: 'draft', color: 'default' },
  [PullRequestState.MERGED]: { label: 'merged', color: 'secondary' },
  [PullRequestState.CLOSED]: { label: 'closed', color: 'error' },
}

// PullRequestsPage lists the pull requests submitted by Codexel in all repositories. The newest is first. The title and the
// state are fetched from GitHub only by the refresh button.
export const PullRequestsPage = () => {
  const { data, error } = useQuery(PullRequestService.method.list, { path: '' })
  const queryClient = useQueryClient()
  const refresh = useMutation(PullRequestService.method.refresh, {
    onSuccess: () =>
      queryClient.invalidateQueries({ queryKey: createConnectQueryKey({ schema: PullRequestService.method.list, cardinality: 'finite' }) }),
  })

  if (error) {
    return <Alert severity="error">{error.message}</Alert>
  }
  const pullRequests = [...(data?.pullRequests ?? [])].reverse()
  return (
    <Box sx={{ height: '100%', overflow: 'auto', p: 2 }}>
      <Stack direction="row" spacing={2} sx={{ alignItems: 'center', mb: 1 }}>
        <Button startIcon={<RefreshIcon />} variant="outlined" size="small" onClick={() => refresh.mutate({})} disabled={refresh.isPending}>
          Refresh
        </Button>
        {refresh.error && <Alert severity="error">{refresh.error.message}</Alert>}
      </Stack>
      {data?.pullRequests.length === 0 && (
        <Typography color="text.secondary">No pull requests. Submit the pull request from the selected revisions in the repository.</Typography>
      )}
      <List dense>
        {pullRequests.map((pr) => {
          const chip = stateChip[pr.state]
          const number = `#${pr.url.split('/').pop()}`
          return (
            <ListItemButton key={`${pr.repository} ${pr.changeId}`} component="a" href={pr.url} target="_blank" rel="noreferrer">
              <ListItemText
                primary={
                  <Stack direction="row" spacing={1} sx={{ alignItems: 'center' }}>
                    {chip && <Chip label={chip.label} color={chip.color} size="small" />}
                    <Typography>{pr.repository.split('/').pop()}</Typography>
                    <Typography>{pr.title || number}</Typography>
                  </Stack>
                }
                secondary={
                  <Typography component="span" variant="body2" color="text.secondary" sx={{ fontFamily: 'monospace' }}>
                    {number} {pr.changeId.slice(0, 8)}
                  </Typography>
                }
              />
            </ListItemButton>
          )
        })}
      </List>
    </Box>
  )
}
