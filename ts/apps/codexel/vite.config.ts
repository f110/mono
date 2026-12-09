import react from '@vitejs/plugin-react'
import { defineConfig } from 'vite'

const apiURL = 'https://127.0.0.1:7480'

export default defineConfig(({ mode }) => {
  return {
    server: {
      host: '127.0.0.1',
      port: 8303,
      proxy: {
        '/mono.codexel': {
          target: apiURL,
          // Node doesn't trust the local CA of Codexel in the keychain.
          secure: false,
        },
      },
    },
    plugins: [react()],
    build: {
      outDir: 'dist_' + mode,
    },
  }
})
