import react from '@vitejs/plugin-react'
import { VitePWA } from 'vite-plugin-pwa'
import { defineConfig } from 'vite'
import vercel from './vercel.json' with { type: 'json' }

// La vista previa usa la misma protección que tendrá la página publicada.
const headers = Object.fromEntries(vercel.headers[0].headers.map(({ key, value }) => [key, value]))

export default defineConfig({
  preview: { headers },
  plugins: [
    react(),
    VitePWA({
      registerType: 'autoUpdate',
      injectRegister: 'script-defer',
      manifest: {
        name: 'Ikóna',
        short_name: 'Ikóna',
        description: 'Tus fotos y vídeos, organizados y en tu dispositivo.',
        lang: 'es',
        display: 'standalone',
        start_url: '/',
        background_color: '#191713',
        theme_color: '#191713',
        icons: [
          { src: 'icono-192.png', sizes: '192x192', type: 'image/png' },
          { src: 'icono-512.png', sizes: '512x512', type: 'image/png' },
          { src: 'icono-movil.png', sizes: '512x512', type: 'image/png', purpose: 'maskable' },
        ],
      },
    }),
  ],
})
