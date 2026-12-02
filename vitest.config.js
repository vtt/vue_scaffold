// The Vue client's tests (test/client), in jsdom: npm test
import { defineConfig } from 'vitest/config'
import vue from '@vitejs/plugin-vue'

export default defineConfig({
  plugins: [ vue() ],
  test: {
    environment: 'jsdom',
    include: [ 'test/client/**/*.test.js' ],
    setupFiles: [ 'test/client/setup.js' ],
    restoreMocks: true
  }
})
