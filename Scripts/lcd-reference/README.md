# RMP LCD 字模

`LCDDotText.swift` 的英數是自繪 5×7，另留兩列下伸。其他支援字元來自 GNU Unifont 16.0.04 原生 8×16／16×16 字模，取子集並以 RMP LCD CJK 名稱封裝，採 SIL OFL 1.1，詳見 THIRD_PARTY_LICENSES.md。每個 BMP 碼位一筆 33 bytes，首 byte 為寬度（0 表示缺字），後接 16 行 MSB-first。執行時唯讀映射，不解析文字檔。所有曲名和機型一律採相同實體格距。曲名的英數一個大點展成 2×2 小點，與 16×16 字元同亮度、不畫半透明邊緣。

```sh
set -e
work=$(mktemp -d)
curl -fsSL https://unifoundry.com/pub/unifont/unifont-16.0.04/font-builds/unifont-16.0.04.hex.gz -o "$work/font.gz"
echo "f9c8c7802453f47be02677176aeac2342ee96d354fad7a26cedcce48e68e1d9f  $work/font.gz" | shasum -a 256 -c -
gzip -dc "$work/font.gz" > "$work/font.hex"
swift Scripts/lcd-reference/main.swift "$work/font.hex" Sources/MidiPlayerApp/Resources/RMPLCD.bin
```
