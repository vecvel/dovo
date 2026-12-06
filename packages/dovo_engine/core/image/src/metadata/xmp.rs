//! XMP packets: XML text carrying properties as elements or as attributes.
//!
//! [`without_location`] takes out every property that says where a picture was taken: the GPS
//! properties of the EXIF schema and the place names of the photo and press schemas. Properties
//! are matched by local name, whatever prefix the packet binds their schema to; a property with a
//! location name in another schema goes too, which only ever removes more.

/// Local names of place properties (GPS ones are matched by their `GPS` prefix).
const PLACE_NAMES: [&str; 12] = [
    "City",
    "State",
    "Country",
    "CountryCode",
    "CountryName",
    "ProvinceState",
    "Location",
    "LocationCreated",
    "LocationShown",
    "Sublocation",
    "WorldRegion",
    "LocationName",
];

fn is_location(qname: &[u8]) -> bool {
    let local = match qname.iter().rposition(|&b| b == b':') {
        Some(i) => &qname[i + 1..],
        None => qname,
    };
    local.starts_with(b"GPS") || PLACE_NAMES.iter().any(|n| n.as_bytes() == local)
}

fn is_name_byte(b: u8) -> bool {
    !(b.is_ascii_whitespace() || matches!(b, b'/' | b'>' | b'=' | b'<' | b'"' | b'\''))
}

/// Where the construct starting at `at` (a `<`) ends, one past its `>`.
fn markup_end(x: &[u8], at: usize) -> usize {
    let find = |from: usize, pat: &[u8]| x[from..].windows(pat.len()).position(|w| w == pat).map(|p| from + p + pat.len());
    let rest = &x[at..];
    let end = if rest.starts_with(b"<!--") {
        find(at + 4, b"-->")
    } else if rest.starts_with(b"<![CDATA[") {
        find(at + 9, b"]]>")
    } else if rest.starts_with(b"<?") {
        find(at + 2, b"?>")
    } else {
        // A tag: the first `>` outside quoted attribute values.
        let mut quote = 0u8;
        let mut i = at + 1;
        loop {
            match x.get(i) {
                None => break None,
                Some(&q) if quote != 0 => {
                    if q == quote {
                        quote = 0;
                    }
                }
                Some(&q @ (b'"' | b'\'')) => quote = q,
                Some(b'>') => break Some(i + 1),
                _ => {}
            }
            i += 1;
        }
    };
    end.unwrap_or(x.len())
}

/// A start tag without its location attributes.
fn clean_tag(tag: &[u8], out: &mut Vec<u8>) {
    let mut i = 1;
    while i < tag.len() && is_name_byte(tag[i]) {
        i += 1;
    }
    out.extend_from_slice(&tag[..i]);
    loop {
        let space = i;
        while i < tag.len() && tag[i].is_ascii_whitespace() {
            i += 1;
        }
        let name = i;
        while i < tag.len() && is_name_byte(tag[i]) {
            i += 1;
        }
        if i == name {
            // `/>`, `>` or something malformed: keep the rest as it is.
            out.extend_from_slice(&tag[space..]);
            return;
        }
        let name_end = i;
        while i < tag.len() && (tag[i].is_ascii_whitespace() || tag[i] == b'=') {
            i += 1;
        }
        if let Some(&q @ (b'"' | b'\'')) = tag.get(i) {
            i += 1;
            while i < tag.len() && tag[i] != q {
                i += 1;
            }
            i = (i + 1).min(tag.len());
        }
        if !is_location(&tag[name..name_end]) {
            out.extend_from_slice(&tag[space..i]);
        }
    }
}

/// The packet without location properties.
pub fn without_location(xmp: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(xmp.len());
    // Depth inside a removed element (0: copying).
    let mut skipping = 0usize;
    let mut i = 0;
    while i < xmp.len() {
        if xmp[i] != b'<' {
            let next = xmp[i..].iter().position(|&b| b == b'<').map_or(xmp.len(), |p| i + p);
            if skipping == 0 {
                out.extend_from_slice(&xmp[i..next]);
            }
            i = next;
            continue;
        }
        let end = markup_end(xmp, i);
        let tag = &xmp[i..end];
        let is_element = tag.len() > 1 && is_name_byte(tag[1]) && !matches!(tag[1], b'!' | b'?');
        let closing = tag.starts_with(b"</");
        let empty = tag.ends_with(b"/>");
        if skipping > 0 {
            if closing {
                skipping -= 1;
            } else if is_element && !empty {
                skipping += 1;
            }
        } else if is_element {
            let name_end = tag[1..].iter().position(|&b| !is_name_byte(b)).map_or(tag.len(), |p| p + 1);
            if is_location(&tag[1..name_end]) {
                if !empty {
                    skipping = 1;
                }
                // Drop the indentation before the removed element.
                while out.last().is_some_and(|b| *b == b' ' || *b == b'\t') {
                    out.pop();
                }
                if out.last() == Some(&b'\n') {
                    out.pop();
                }
            } else {
                clean_tag(tag, &mut out);
            }
        } else {
            out.extend_from_slice(tag);
        }
        i = end;
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strips_elements_and_attributes() {
        let packet = br#"<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>
<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
 <rdf:Description rdf:about="" xmlns:exif="http://ns.adobe.com/exif/1.0/" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
   exif:GPSLatitude="51,30.0N" photoshop:City='London' xmp:Rating="5" exif:GPSLongitude="0,7.5W">
  <exif:GPSAltitude>12/1</exif:GPSAltitude>
  <Iptc4xmpExt:LocationShown><rdf:Bag><rdf:li><Iptc4xmpExt:City>Paris</Iptc4xmpExt:City></rdf:li></rdf:Bag></Iptc4xmpExt:LocationShown>
  <dc:title><rdf:Alt><rdf:li xml:lang="x-default">Bridge &amp; river</rdf:li></rdf:Alt></dc:title>
  <photoshop:Country/>
  <!-- <exif:GPSLatitude>in a comment stays</exif:GPSLatitude> -->
 </rdf:Description>
</rdf:RDF></x:xmpmeta>
<?xpacket end="w"?>"#;
        let clean = without_location(packet);
        let text = String::from_utf8(clean).unwrap();
        for gone in ["51,30.0N", "London", "0,7.5W", "12/1", "Paris", "LocationShown", "photoshop:Country"] {
            assert!(!text.contains(gone), "{gone} left in {text}");
        }
        for kept in ["xmp:Rating=\"5\"", "Bridge &amp; river", "rdf:about=\"\"", "in a comment stays", "<?xpacket end=\"w\"?>"] {
            assert!(text.contains(kept), "{kept} missing from {text}");
        }
        // Nothing to remove: unchanged.
        let plain = b"<x:xmpmeta><rdf:Description dc:format='image/png'/></x:xmpmeta>";
        assert_eq!(without_location(plain), plain.to_vec());
    }

    #[test]
    fn malformed_packets() {
        for bad in [&b"<"[..], b"<exif:GPSLatitude", b"<a b='", b"</>", b"<exif:GPSAltitude><x>", b"<!--", b"<a exif:GPSx=>"] {
            let _ = without_location(bad);
        }
    }
}
