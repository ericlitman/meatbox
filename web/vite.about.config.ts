import { defineConfig, type Plugin } from 'vite'

function singleFile(name: string): Plugin {
  return {
    name: 'single-file',
    enforce: 'post',
    generateBundle(_, bundle) {
      const page = bundle['about.html']
      if (page?.type !== 'asset') throw new Error('about.html is missing from the bundle')
      let html = String(page.source)
      for (const [path, file] of Object.entries(bundle)) {
        if (file === page) continue
        const [tag, inline] =
          file.type === 'chunk'
            ? [
                /<script\b[^>]*\ssrc="[^"]*"[^>]*><\/script>/,
                `<script type="module">${file.code.replaceAll('</script', '<\\/script')}</script>`,
              ]
            : [/<link\b[^>]*rel="stylesheet"[^>]*>/, `<style>${file.source}</style>`]
        if (!tag.test(html)) throw new Error(`${path} has no tag to replace`)
        html = html.replace(tag, () => inline)
        delete bundle[path]
      }
      page.source = html
      page.fileName = name
    },
  }
}

export default defineConfig({
  plugins: [singleFile('About.html')],
  build: {
    outDir: '../Apps/MeatboxMac/Sources/About',
    emptyOutDir: false,
    copyPublicDir: false,
    assetsInlineLimit: Number.MAX_SAFE_INTEGER,
    modulePreload: false,
    rolldownOptions: {
      input: 'about.html',
      output: { codeSplitting: false, comments: { legal: true } },
    },
  },
})
