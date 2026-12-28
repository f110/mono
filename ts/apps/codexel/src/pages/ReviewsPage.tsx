import { useQuery } from '@connectrpc/connect-query'
import { Alert, Box, Chip, Table, TableBody, TableCell, TableHead, TablePagination, TableRow, Typography } from '@mui/material'
import { keepPreviousData } from '@tanstack/react-query'
import { useNavigate, useSearch } from '@tanstack/react-router'
import { ReviewService } from '../connect/codexel_pb.js'
import { stateChip } from '../lib/review.ts'

const pageSize = 25

// ReviewsPage lists the reviews of all repositories. The newest is first. The tokens of the pages up to the current page are kept
// in the URL so that going back from the review shows the same page.
export const ReviewsPage = () => {
  const pages = useSearch({ from: '/reviews' }).pages ?? []
  const { data, error, isPlaceholderData } = useQuery(
    ReviewService.method.list,
    { path: '', pageSize, pageToken: pages.at(-1) ?? '' },
    { placeholderData: keepPreviousData },
  )
  const navigate = useNavigate()

  if (error) {
    return <Alert severity="error">{error.message}</Alert>
  }
  const movePage = (next: string[]) => {
    void navigate({ to: '/reviews', search: { pages: next.length > 0 ? next : undefined } })
  }
  return (
    <Box sx={{ height: '100%', display: 'flex', flexDirection: 'column' }}>
      <Box key={pages.length} sx={{ flex: 1, minHeight: 0, overflow: 'auto', px: 2, pb: 2 }}>
        <Box sx={{ maxWidth: 960, mx: 'auto', pt: 2 }}>
          {data?.totalSize === 0 && (
            <Typography color="text.secondary">
              No reviews. Start the review from the selected revisions in the repository (v) or the commits of the agent.
            </Typography>
          )}
          {data && data.reviews.length > 0 && (
            <Table size="small" stickyHeader>
              <TableHead>
                <TableRow>
                  <TableCell>State</TableCell>
                  <TableCell>Repository</TableCell>
                  <TableCell>Change ID</TableCell>
                  <TableCell align="right">Round</TableCell>
                  <TableCell align="right">Unresolved</TableCell>
                  <TableCell>Updated</TableCell>
                </TableRow>
              </TableHead>
              <TableBody>
                {data.reviews.map((r) => (
                  <TableRow
                    key={r.id}
                    hover
                    onClick={() => navigate({ to: '/reviews/$reviewId', params: { reviewId: r.id } })}
                    sx={{ cursor: 'pointer' }}
                  >
                    <TableCell>
                      <Chip label={stateChip[r.state].label} color={stateChip[r.state].color} size="small" />
                    </TableCell>
                    <TableCell sx={{ whiteSpace: 'nowrap' }}>{r.repository.split('/').pop()}</TableCell>
                    <TableCell sx={{ width: '100%', fontFamily: 'monospace' }}>{r.changeIds.map((c) => c.slice(0, 8)).join(' ')}</TableCell>
                    <TableCell align="right">{r.rounds.length}</TableCell>
                    <TableCell align="right">{r.comments.filter((c) => !c.resolved).length}</TableCell>
                    <TableCell sx={{ whiteSpace: 'nowrap' }}>{new Date(Number(r.updatedAt) * 1000).toLocaleString()}</TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          )}
        </Box>
      </Box>
      {data && data.totalSize > 0 && (
        <TablePagination
          component="div"
          count={data.totalSize}
          page={pages.length}
          rowsPerPage={pageSize}
          rowsPerPageOptions={[]}
          onPageChange={(_, page) => movePage(page > pages.length ? [...pages, data.nextPageToken] : pages.slice(0, -1))}
          slotProps={{ actions: { nextButton: { disabled: isPlaceholderData || !data.nextPageToken } } }}
          sx={{ flexShrink: 0, width: '100%', maxWidth: 960, mx: 'auto' }}
        />
      )}
    </Box>
  )
}
