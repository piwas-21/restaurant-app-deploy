
	header X-Robots-Tag "noindex, nofollow"
	@previewWrite {
		not method GET HEAD OPTIONS
	}
	handle @previewWrite {
		respond "Deze voorbeeldsite is alleen-lezen." 403
	}
