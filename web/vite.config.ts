import { defineConfig } from 'vite'

export default defineConfig({
  build: {
    rolldownOptions: {
      output: {
        codeSplitting: {
          groups: [
            { name: 'three-core', test: /\/three\/build\/three\.core\.js$/, priority: 1 },
            { name: 'three', test: /\/node_modules\/three\// },
          ],
        },
      },
    },
  },
})
