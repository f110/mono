import { useEffect } from 'react'
import { createClient } from '@connectrpc/connect'
import { useRouter } from '@tanstack/react-router'
import { ReviewService, ReviewState } from '../connect/codexel_pb.js'
import { transport } from '../providers/AppProvider.tsx'

const retryInterval = 3000

// useRoundNotification shows the notification of the browser when the next round of the review is started. Clicking it opens the
// review. The tabs share the tag of the notification so that one notification is shown even if multiple tabs are open.
export const useRoundNotification = () => {
  const router = useRouter()

  useEffect(() => {
    const abort = new AbortController()
    const client = createClient(ReviewService, transport)
    const watch = async () => {
      while (!abort.signal.aborted) {
        try {
          for await (const { review } of client.watch({}, { signal: abort.signal })) {
            if (review?.state !== ReviewState.OPEN || !('Notification' in window) || Notification.permission !== 'granted') {
              continue
            }
            const notification = new Notification(`Round ${review.rounds.length} of the review is started`, {
              body: `${review.repository.split('/').pop()} ${review.changeIds.map((c) => c.slice(0, 8)).join(' ')}`,
              tag: `review-${review.id}-${review.rounds.length}`,
            })
            notification.onclick = () => {
              window.focus()
              notification.close()
              void router.navigate({ to: '/reviews/$reviewId', params: { reviewId: review.id } })
            }
          }
        } catch {
          if (abort.signal.aborted) {
            return
          }
        }
        await new Promise((resolve) => setTimeout(resolve, retryInterval))
      }
    }
    watch()
    return () => abort.abort()
  }, [router])
}
