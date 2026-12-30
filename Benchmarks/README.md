# Benchmark STT Indonesia (#81)

Membandingkan model lokal pada rekaman suaramu sendiri: ARBO `v7-soup50` dan `v4-distill`, WhisperKit `openai_whisper-base` (bahasa dipaksa `id`), `spacewave` streaming Zipformer2, dan `tinyasr` (paket `id-ms`).

**Rekaman bersifat pribadi.** Simpan di luar repo dan jangan unggah. Hanya `results.md` (angka saja) yang aman ditempel ke issue; `transcripts.tsv` memuat isi ucapan.

## Menjalankan

Dari folder utama repo:

```sh
swift run KansoBenchmark record ~/kanso-benchmark          # baca 24 kalimat; bisa dilanjutkan kapan saja
scripts/fetch-sherpa-onnx.sh                               # runtime untuk spacewave
scripts/fetch-tinyasr.sh                                   # library tinyasr (perlu Rust)
swift run -c release KansoBenchmark run ~/kanso-benchmark  # unduh model (~350 MB, sekali), lalu uji
```

Uji sebagian model dengan menyebut namanya, misalnya `run ~/kanso-benchmark spacewave`.

## Memakai rekaman lain

Isi `clips.tsv` di folder itu, satu baris per rekaman: `file<TAB>kondisi<TAB>transkrip`. Format audio apa pun yang dibaca macOS bisa dipakai. Tulis persis yang diucapkan dan hindari angka, karena sebagian model menulis "lima" sebagai "5". `keywords.txt` berisi satu kata kunci per baris.

## Cara membaca hasil

- **WER**: kata yang salah, hilang, atau berlebih dibagi jumlah kata; makin kecil makin baik. Huruf besar, tanda baca, dan aksen diabaikan untuk semua model.
- Dua puluhan kalimat dari satu orang hanya menunjukkan selisih besar. Jangan memutuskan dari selisih beberapa persen.
- **Latency** dan **real-time factor** diukur setelah model dimuat.
- **Peak RSS** hanya memori proses. WhisperKit juga memakai Neural Engine, yang tidak ikut terhitung.
