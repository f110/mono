dropbox: {
	app_key!:   string & !=""
	token_file: string | *"~/.config/scanfiler/token.json"
}
folders: {
	watch:   string | *"/ScanSnap"
	archive: string | *"/書類"
	review:  string | *"/ScanSnap/要確認"
}
sakura: {
	api_key!: string & !=""
	model:    string | *"gpt-oss-120b"
}
ocrmypdf: string | *"ocrmypdf"
