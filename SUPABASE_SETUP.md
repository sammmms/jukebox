# Supabase & Deployment Setup (`party-jukebox`)

Dokumentasi referensi cepat untuk backend Supabase dan deployment Vercel.

## 1. Informasi Project Supabase
- **Akun Email:** `samuelonasis1@gmail.com`
- **Project Ref:** `agagcdciaetblonyodwo`
- **Supabase URL:** `https://agagcdciaetblonyodwo.supabase.co`
- **Dashboard:** https://supabase.com/dashboard/project/agagcdciaetblonyodwo
- **Region / Session Pooler (IPv4):** `aws-0-ap-southeast-1.pooler.supabase.com:5432` (user: `postgres.agagcdciaetblonyodwo`)
  > Catatan: Host langsung `db.agagcdciaetblonyodwo.supabase.co` hanya memakai IPv6. Untuk koneksi dari jaringan IPv4 (seperti `psql` lokal), gunakan Session Pooler di atas.

## 2. Environment Variables
Semua kredensial lokal disimpan di `.env.local` (sudah masuk `.gitignore`, **jangan** di-commit).

### Wajib di Vercel (`Project Settings → Environment Variables`)
| Variable | Fungsi |
| :--- | :--- |
| `SUPABASE_URL` | URL project Supabase (`https://agagcdciaetblonyodwo.supabase.co`) |
| `SUPABASE_SERVICE_ROLE_KEY` | Dipakai server/Lambda untuk membaca & menulis ke Supabase (bypass RLS) |
| `SUPABASE_ANON_KEY` | Dipakai frontend (`/api/config`) untuk **Supabase Realtime** (read-only via RLS) |

### Tambahan di Lokal (`.env.local` saja)
| Variable | Fungsi |
| :--- | :--- |
| `DATABASE_URL` | Connection string Postgres (Session Pooler) untuk menjalankan migrasi SQL via `psql` |
| `SUPABASE_SECRET_KEY` | Secret key baru Supabase (`sb_secret_...`) |
| `SUPABASE_ACCOUNT_EMAIL` | Catatan akun pemilik (`samuelonasis1@gmail.com`) |

## 3. Skema Database & Migrasi (Opsi 2)
Migrasi didefinisikan di [`supabase_opsi2.sql`](supabase_opsi2.sql):
- `public.jukebox_rooms` — metadata room, `currentSong`, `playedHistory`, `partyHost`, `currentVolume`, `activeDevices`
- `public.jukebox_queue` — antrean lagu per baris (atomik, diurutkan `upvotes DESC, position ASC, added_at ASC`)
- `public.jukebox_logs` — activity feed per baris (atomik, tidak bisa tertimpa heartbeat/sync)
- **RPC Atomik:**
  - `jukebox_enqueue_item` — tambah antrean dengan lock per room
  - `jukebox_pop_next_track` — pop lagu berikutnya dengan lock anti *double-skip* & pengecekan `expected_video_id`
  - `jukebox_toggle_upvote` — toggle vote secara atomik
  - `jukebox_reorder_queue` — update urutan drag-and-drop secara atomik
- **Realtime & RLS:** RLS aktif dengan policy `SELECT` read-only untuk `anon`/`authenticated`, dan ketiga tabel terdaftar di `supabase_realtime` publication.

Menjalankan ulang migrasi dari lokal (bersifat idempoten):
```bash
source .env.local && psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase_opsi2.sql
```
