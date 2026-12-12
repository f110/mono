import { useQuery } from '@connectrpc/connect-query'
import { Alert, Box, Chip, Table, TableBody, TableCell, TableHead, TableRow, Typography } from '@mui/material'
import { useNavigate } from '@tanstack/react-router'
import { ReviewService } from '../connect/codexel_pb.js'
import { stateChip } from '../lib/review.ts'

// ReviewsPage lists the reviews of all repositories.
export const ReviewsPage = () => {
  const { data, error } = useQuery(ReviewService.method.list, { path: '' })
  const navigate = useNavigate()

  if (error) {
    return <Alert severity="error">{error.message}</Alert>
  }
  return (
    <Box sx={{ height: '100%', overflow: 'auto', px: 2, pb: 2 }}>
      <Box sx={{ maxWidth: 960, mx: 'auto', pt: 2 }}>
        {data?.reviews.length === 0 && (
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
  )
}
