import { createRootRoute, createRoute, createRouter, redirect } from '@tanstack/react-router'
import { Layout } from './components/Layout.tsx'
import { AgentsPage } from './pages/AgentsPage.tsx'
import { PullRequestsPage } from './pages/PullRequestsPage.tsx'
import { RepositoriesPage } from './pages/RepositoriesPage.tsx'
import { ReviewPage } from './pages/ReviewPage.tsx'
import { ReviewsPage } from './pages/ReviewsPage.tsx'

const rootRoute = createRootRoute({
  component: Layout,
  notFoundComponent: () => <p>Not Found</p>,
})

const indexRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: '/',
  beforeLoad: () => {
    throw redirect({ to: '/agents' })
  },
})

const agentsRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: '/agents',
  validateSearch: (search: Record<string, unknown>): { pane?: string } => ({
    pane: typeof search.pane === 'string' ? search.pane : undefined,
  }),
  component: AgentsPage,
})

const repositoriesRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: '/repositories',
  validateSearch: (search: Record<string, unknown>): { path?: string } => ({
    path: typeof search.path === 'string' ? search.path : undefined,
  }),
  component: RepositoriesPage,
})

const reviewsRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: '/reviews',
  validateSearch: (search: Record<string, unknown>): { pages?: string[] } => ({
    pages: Array.isArray(search.pages) && search.pages.every((v) => typeof v === 'string') ? search.pages : undefined,
  }),
  component: ReviewsPage,
})

const reviewRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: '/reviews/$reviewId',
  component: ReviewPage,
})

const pullRequestsRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: '/pull-requests',
  component: PullRequestsPage,
})

const routeTree = rootRoute.addChildren([indexRoute, agentsRoute, repositoriesRoute, reviewsRoute, reviewRoute, pullRequestsRoute])

export const router = createRouter({ routeTree })

declare module '@tanstack/react-router' {
  interface Register {
    router: typeof router
  }
}
