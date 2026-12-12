import { createConnectQueryKey, useMutation, useQuery } from '@connectrpc/connect-query'
import { Alert, Box, Button, Chip, Stack, Table, TableBody, TableCell, TableHead, TableRow, Typography } from '@mui/material'
import RefreshIcon from '@mui/icons-material/Refresh'
import { useQueryClient } from '@tanstack/react-query'
import { PullRequestService, PullRequestState } from '../connect/codexel_pb.js'

const stateChip: Record<PullRequestState, { label: string; color: 'default' | 'success' | 'secondary' | 'error'; variant?: 'outlined' }> = {
  [PullRequestState.UNSPECIFIED]: { label: 'unknown', color: 'default', variant: 'outlined' },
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
      <Box sx={{ maxWidth: 960, mx: 'auto' }}>
        <Stack direction="row" spacing={2} sx={{ alignItems: 'center', mb: 1 }}>
          <Button startIcon={<RefreshIcon />} variant="outlined" size="small" onClick={() => refresh.mutate({})} disabled={refresh.isPending}>
            Refresh
          </Button>
          {refresh.error && <Alert severity="error">{refresh.error.message}</Alert>}
        </Stack>
        {data?.pullRequests.length === 0 && (
          <Typography color="text.secondary">No pull requests. Submit the pull request from the selected revisions in the repository.</Typography>
        )}
        {pullRequests.length > 0 && (
          <Table size="small" stickyHeader>
            <TableHead>
              <TableRow>
                <TableCell>State</TableCell>
                <TableCell>Pull Request</TableCell>
                <TableCell>Title</TableCell>
                <TableCell>Change ID</TableCell>
              </TableRow>
            </TableHead>
            <TableBody>
              {pullRequests.map((pr) => {
                const chip = stateChip[pr.state]
                const number = `${pr.repository.split('/').pop()}#${pr.url.split('/').pop()}`
                return (
                  <TableRow
                    key={`${pr.repository} ${pr.changeId}`}
                    hover
                    onClick={() => window.open(pr.url, '_blank', 'noreferrer')}
                    sx={{ cursor: 'pointer' }}
                  >
                    <TableCell><Chip label={chip.label} color={chip.color} variant={chip.variant} size="small" /></TableCell>
                    <TableCell sx={{ whiteSpace: 'nowrap' }}>{number}</TableCell>
                    <TableCell sx={{ width: '100%' }}>{pr.title || number}</TableCell>
                    <TableCell sx={{ fontFamily: 'monospace', whiteSpace: 'nowrap' }}>{pr.changeId.slice(0, 8)}</TableCell>
                  </TableRow>
                )
              })}
            </TableBody>
          </Table>
        )}
      </Box>
    </Box>
  )
}
