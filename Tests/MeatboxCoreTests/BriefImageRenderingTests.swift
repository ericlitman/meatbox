#if os(macOS)
    import Testing

    @MainActor
    @Test func briefImagesDecodeInPlaceAndKeepAShortBoxWhenTheyFail() async throws {
        let web = try await BriefPage().render("""
        <style>img { display: block; width: 100%; height: auto }</style>
        <img alt="Daytime sky after the change" src="data:image/png;base64,AAAA">
        <script>
          const added = new Image();
          added.src = 'data:image/gif;base64,R0lGODlhAQABAAAAACw=';
          document.body.append(added);
        </script>
        """, width: 390)
        let check = """
        [...document.images].map(i => i.decoding).join() + ' ' +
          (document.images[0].getBoundingClientRect().height < 100)
        """
        #expect(try await evalBrief(web, check) as? String == "sync,sync true")
    }
#endif
