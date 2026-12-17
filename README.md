# 幫我填表單

高中生、大學生互填問卷的平台。幫別人填問卷賺點數，用點數讓更多人填你的。

## 機制

- 新註冊送 10 點
- 填完別人的問卷，輸入完成碼，拿到「預估分鐘數」的點數；對方扣同樣點數
- 首頁依發問卷者的點數排序，點數不夠付一份回覆的問卷會暫停曝光
- 完成碼輸錯 5 次就不能再領那份；同一人同時最多上架 3 份

## 檔案

- `index.html`：整個網站（單一檔案，不用 build）
- `schema.sql`：Supabase 資料庫結構，已套用到 bangwo-form project
- 網址加 `?demo=1` 可用假資料試玩

## 上線步驟

1. Vercel → Add New → Project → Import 這個 GitHub repo → Deploy（不用改任何設定）
2. Supabase → Authentication → URL Configuration
   - Site URL 填 Vercel 給的網址
   - Redirect URLs 加同一個網址
3. （選做）Google 登入：Supabase → Authentication → Providers → Google，貼上 Google Cloud 的 OAuth Client ID 和 Secret
