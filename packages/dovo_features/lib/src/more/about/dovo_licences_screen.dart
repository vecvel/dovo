// OWNER: UX-42 (restored by FIX-LICENSES, owner decision 2026-10-16)
// EXTENDED: S4-W (PdfBox-Android's entry names the S4 PDF tools and carries Apache PDFBox's NOTICE.)
//
// Settings › About › Open-source licences (ARCH §17.1, §20.3, §20.4): a plain, custom page (no
// Material LicensePage) listing
// * the explicit notices of what the app bundles outside Dart packages ([dovoBundledNotices]):
//   mpv/FFmpeg and the libraries built with them (LGPL and permissive), whisper.cpp/ggml (MIT), the
//   OpenAI Whisper and Silero VAD models (MIT), AndroidX Media3 (Apache-2.0), SQLite (public domain),
//   and the reference tables of Dovo's own decoders (audio and video, Opus, the image formats);
// * every [LicenseRegistry] entry: Flutter's own NOTICES (Dart packages, engine), the Figtree app
//   font ([registerDovoLicenses]) and the editor's content fonts (registered by the app router
//   through `registerContentFontLicenses`), all OFL-1.1.
// Each row opens in place to show its licence text.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:dovo_platform/dovo_platform.dart';

import '../../library/library_widgets.dart';

/// A licence notice the app shows by itself, for code or data that does not come with a Dart
/// package's LICENSE file (native libraries, models).
@immutable
final class BundledLicenseNotice {
  /// Creates a notice.
  const BundledLicenseNotice({
    required this.name,
    required this.licence,
    required this.usedFor,
    required this.text,
    this.platforms,
  });

  /// The component's name as the page lists it.
  final String name;

  /// The licence, as an SPDX-style short name.
  final String licence;

  /// What the component does in Dovo, in plain words.
  final String usedFor;

  /// The notice: copyright lines and licence text or terms.
  final String text;

  /// The platforms whose app bundles it (null: every platform).
  final Set<TargetPlatform>? platforms;
}

const String _mitPermission = 'Permission is hereby granted, free of charge, to any person obtaining a copy of this '
    'software and associated documentation files (the "Software"), to deal in the Software without restriction, '
    'including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or '
    'sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the '
    'following conditions:\n\n'
    'The above copyright notice and this permission notice shall be included in all copies or substantial portions '
    'of the Software.\n\n'
    'THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED '
    'TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL '
    'THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF '
    'CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER '
    'DEALINGS IN THE SOFTWARE.';

const String _lgplTerms = 'This library is free software; you can redistribute it and/or modify it under the terms '
    'of the GNU Lesser General Public License as published by the Free Software Foundation; either version 2.1 of '
    'the License, or (at your option) any later version.\n\n'
    'This library is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the '
    'implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU Lesser General Public '
    'License for more details: https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html\n\n'
    'Dovo links this library dynamically and does not modify it.';

const String _apacheTerms = 'Licensed under the Apache License, Version 2.0 (the "License"); you may not use this '
    'file except in compliance with the License. You may obtain a copy of the License at '
    'https://www.apache.org/licenses/LICENSE-2.0\n\n'
    'Unless required by applicable law or agreed to in writing, software distributed under the License is '
    'distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See '
    'the License for the specific language governing permissions and limitations under the License.';

/// The NOTICE of Apache PDFBox that PdfBox-Android carries (github.com/TomRoush/PdfBox-Android,
/// NOTICE.txt), shown with its entry as Apache-2.0 §4 (d) asks; the AAR's bundled resources follow.
const String _pdfBoxNotice = 'Apache PDFBox\n'
    'Copyright 2014 The Apache Software Foundation\n\n'
    'This product includes software developed at The Apache Software Foundation (http://www.apache.org/).\n\n'
    'Based on source code originally developed in the PDFBox and FontBox projects.\n'
    'Copyright (c) 2002-2007, www.pdfbox.org\n\n'
    'Based on source code originally developed in the PaDaF project.\n'
    'Copyright (c) 2010 Atos Worldline SAS\n\n'
    'Includes the Adobe Glyph List\n'
    'Copyright 1997, 1998, 2002, 2007, 2010 Adobe Systems Incorporated.\n\n'
    'Includes the Zapf Dingbats Glyph List\n'
    'Copyright 2002, 2010 Adobe Systems Incorporated.\n\n'
    'Includes the Script Property (Scripts-10.0.0.txt)\n'
    'Copyright 2017 Unicode, Inc.\n\n'
    'PdfBox-Android also bundles the Liberation Sans fallback font (SIL Open Font License 1.1) and Adobe '
    'CMap and AFM resources (BSD-style Adobe licences), as Apache PDFBox ships them.';

const String _playerLibraries = 'Video player (libmpv build of media_kit)';
const String _playerSource = 'Builds and their sources: https://github.com/media-kit/libmpv-darwin-build and '
    'https://github.com/media-kit/libmpv-android-video-build';

/// The explicit notices (ARCH §20.4 "Licences screen"), in page order.
const List<BundledLicenseNotice> dovoBundledNotices = [
  BundledLicenseNotice(
    name: 'mpv',
    licence: 'LGPL-2.1-or-later',
    usedFor: 'Video player',
    text: 'Copyright © the mpv developers. https://mpv.io\n\n$_lgplTerms\n\n$_playerSource',
  ),
  BundledLicenseNotice(
    name: 'FFmpeg',
    licence: 'LGPL-2.1-or-later',
    usedFor: 'Video player: decoding and file formats',
    text: 'This software uses code of FFmpeg (https://ffmpeg.org) licensed under the LGPLv2.1, and its source can be '
        'downloaded at https://ffmpeg.org/download.html\n\n'
        'Copyright © the FFmpeg developers.\n\n$_lgplTerms\n\n$_playerSource',
  ),
  BundledLicenseNotice(
    name: 'FFmpeg (DTS, TrueHD, WMA, VC-1, WMV, VP3 and RealMedia references)',
    licence: 'LGPL-2.1-or-later',
    usedFor: 'Dovo\'s own DTS, Dolby TrueHD, WMA, VC-1, Windows Media Video 7/8, VP3, RealVideo, RealAudio and '
        'ATRAC3 decoders: reference number and code tables and the bit-exact integer reconstruction',
    text: 'Dovo\'s DTS decoder uses number tables from FFmpeg\'s libavcodec (the ADPCM and high-frequency vector '
        'codebooks, the integer synthesis windows, modulation constants and LFE filters, the joint scale '
        'factors and the lossless frequency band assembly coefficients), and its integer reconstruction and '
        'TrueHD matrix noise were written with reference to FFmpeg\'s DTS and MLP decoders and use its TrueHD '
        'noise table. Dovo\'s WMA decoders (WMA 7/8, WMA 9 Professional and WMA 9 Lossless) use the WMA code '
        'tables from FFmpeg\'s libavcodec (the Huffman and run-level codes, scale factor, coefficient and band '
        'tables), and Dovo\'s VC-1 decoder (WMV3, WVC1, WMVA) uses the VC-1 code tables from it (the '
        'variable-length codes, coefficient, motion vector and quantizer tables). Dovo\'s Windows Media Video '
        '7/8 decoder (WMV1, WMV2, and MPEG-4 v3) uses code tables from it (macroblock pattern, coefficient, DC '
        'and motion vector tables, the adaptive block transform scans and the J-frame tables). These decoders, '
        'including the J-frame spatial prediction, were written with reference to FFmpeg\'s WMA, VC-1 and '
        'Windows Media Video decoders. Dovo\'s VP3.1 decoding uses VP3\'s fixed setup tables from it (the base '
        'quantization matrices, the DC and AC scale factors, the loop filter limits and the 80 token code '
        'tables). Dovo\'s RealVideo 1.0/2.0 and 3.0/4.0 decoders use code and quantizer '
        'tables from it (the H.263 version 2 tables of RealVideo 2.0, RealVideo 1.0\'s DC code, the coded block '
        'pattern, coefficient, intra mode and macroblock type codes of RealVideo 3.0/4.0, and their deblocking '
        'tables), and Dovo\'s Cook, ATRAC3, RealAudio 14.4, RealAudio 28.8 and Sipro decoders use its number '
        'tables (codebooks, quantizer, gain and window tables, and Cook\'s noise-fill sign sequence); these '
        'decoders were written with reference to FFmpeg\'s RealMedia decoders. FFmpeg (https://ffmpeg.org) is '
        'licensed under the LGPLv2.1; its source '
        'can be downloaded at https://ffmpeg.org/download.html. The source of Dovo\'s files derived from it is '
        'available on request.\n\n'
        'Copyright © the FFmpeg developers.\n\n$_lgplTerms',
  ),
  BundledLicenseNotice(
    name: 'FriBidi',
    licence: 'LGPL-2.1-or-later',
    usedFor: '$_playerLibraries: right-to-left subtitles',
    text: 'Copyright © the FriBidi authors. https://github.com/fribidi/fribidi\n\n$_lgplTerms',
  ),
  BundledLicenseNotice(
    name: 'libass',
    licence: 'ISC',
    usedFor: '$_playerLibraries: styled subtitles',
    text: 'Copyright © 2006-2016 libass contributors. https://github.com/libass/libass\n\n'
        'Permission to use, copy, modify, and distribute this software for any purpose with or without fee is hereby '
        'granted, provided that the above copyright notice and this permission notice appear in all copies.\n\n'
        'THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES WITH REGARD TO THIS SOFTWARE '
        'INCLUDING ALL IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR '
        'ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES WHATSOEVER RESULTING FROM LOSS OF '
        'USE, DATA OR PROFITS, WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF '
        'OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.',
  ),
  BundledLicenseNotice(
    name: 'dav1d',
    licence: 'BSD-2-Clause',
    usedFor: 'AV1 video (on iPhone and iPad without hardware AV1, Dovo\'s own player uses it directly)',
    text: 'Copyright © 2018-2024, VideoLAN and dav1d authors. All rights reserved.\n\n'
        'Redistribution and use in source and binary forms, with or without modification, are permitted provided '
        'that the following conditions are met:\n\n'
        '1. Redistributions of source code must retain the above copyright notice, this list of conditions and the '
        'following disclaimer.\n'
        '2. Redistributions in binary form must reproduce the above copyright notice, this list of conditions and '
        'the following disclaimer in the documentation and/or other materials provided with the distribution.\n\n'
        'THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR IMPLIED '
        'WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A '
        'PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT OWNER OR CONTRIBUTORS BE LIABLE FOR ANY '
        'DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, '
        'PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) '
        'HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING '
        'NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE '
        'POSSIBILITY OF SUCH DAMAGE.',
  ),
  BundledLicenseNotice(
    name: 'Opus reference implementation (RFC 6716)',
    licence: 'BSD-3-Clause',
    usedFor: 'Dovo\'s own Opus decoder: the codec\'s normative number tables (SILK codebooks and probability '
        'tables, CELT band, allocation and energy tables, window and transform rotations)',
    platforms: {TargetPlatform.iOS},
    text: 'Dovo\'s Opus decoder uses number tables from the Opus reference implementation (RFC 6716, '
        'https://opus-codec.org).\n\n'
        'Copyright 2001-2023 Xiph.Org, Skype Limited, Octasic, Jean-Marc Valin, Timothy B. Terriberry, CSIRO, '
        'Gregory Maxwell, Mark Borgerding, Erik de Castro Lopo, Mozilla, Amazon\n\n'
        'Redistribution and use in source and binary forms, with or without modification, are permitted provided '
        'that the following conditions are met:\n\n'
        '- Redistributions of source code must retain the above copyright notice, this list of conditions and the '
        'following disclaimer.\n'
        '- Redistributions in binary form must reproduce the above copyright notice, this list of conditions and '
        'the following disclaimer in the documentation and/or other materials provided with the distribution.\n'
        '- Neither the name of Internet Society, IETF or IETF Trust, nor the names of specific contributors, may be '
        'used to endorse or promote products derived from this software without specific prior written '
        'permission.\n\n'
        'THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR IMPLIED '
        'WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A '
        'PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT OWNER OR CONTRIBUTORS BE LIABLE FOR ANY '
        'DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, '
        'PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) '
        'HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING '
        'NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE '
        'POSSIBILITY OF SUCH DAMAGE.',
  ),
  BundledLicenseNotice(
    name: 'Image format references (JPEG, TIFF fax, WebP, colour)',
    licence: 'IJG, BSD-3-Clause, libtiff, MIT',
    usedFor: 'Dovo\'s own image engine: reference number and code tables (JPEG transform constants, progressive '
        'smoothing, fax codes, WebP lossless distances and colour conversion, chromatic adaptation)',
    platforms: {TargetPlatform.iOS},
    text: 'This software is based in part on the work of the Independent JPEG Group: Dovo\'s JPEG decoder uses '
        'the integer DCT constants of the full-size and reduced-size inverse transforms (also in its NEON '
        'kernels) and the progressive block smoothing tables as libjpeg and libjpeg-turbo '
        '(https://libjpeg-turbo.org) define them. Dovo\'s TIFF reader decodes CCITT T.4 and T.6 fax with the code '
        'tables of LibTIFF (https://libtiff.gitlab.io/libtiff). Dovo\'s WebP decoder uses libwebp\'s lossless '
        'distance map and its fixed-point Y\'CbCr-to-RGB constants (https://developers.google.com/speed/webp). '
        'Dovo\'s colour management adapts white points with the Bradford matrix as the ICC specification and '
        'Little CMS (https://www.littlecms.com) give it. The decoders are Dovo\'s own code.\n\n'
        'libjpeg-turbo: Copyright (C) 2009-2026 D. R. Commander. The libjpeg software is copyright (C) 1991-2020, '
        'Thomas G. Lane, Guido Vollbeding (the Independent JPEG Group). Redistribution and use in source and binary '
        'forms, with or without modification, are permitted provided that the following conditions are met: '
        'redistributions of source code must retain the above copyright notice, this list of conditions and the '
        'following disclaimer; redistributions in binary form must reproduce the above copyright notice, this list of '
        'conditions and the following disclaimer in the documentation and/or other materials provided with the '
        'distribution; neither the name of the libjpeg-turbo Project nor the names of its contributors may be used to '
        'endorse or promote products derived from this software without specific prior written permission.\n\n'
        'libwebp: Copyright (c) 2010, Google Inc. All rights reserved. Redistribution and use in source and binary '
        'forms, with or without modification, are permitted provided that the following conditions are met: '
        'redistributions of source code must retain the above copyright notice, this list of conditions and the '
        'following disclaimer; redistributions in binary form must reproduce the above copyright notice, this '
        'list of conditions and the following disclaimer in the documentation and/or other materials provided '
        'with the distribution; neither the name of Google nor the names of its contributors may be used to '
        'endorse or promote products derived from this software without specific prior written permission.\n\n'
        'THE SOFTWARE ABOVE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR '
        'IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS '
        'FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE '
        'FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT '
        'LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS '
        'INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR '
        'TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF '
        'ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.\n\n'
        'LibTIFF: Copyright © 1988-1997 Sam Leffler. Copyright © 1991-1997 Silicon Graphics, Inc. Permission to '
        'use, copy, modify, distribute, and sell this software and its documentation for any purpose is hereby '
        'granted without fee, provided that (i) the above copyright notices and this permission notice appear in '
        'all copies of the software and related documentation, and (ii) the names of Sam Leffler and Silicon '
        'Graphics may not be used in any advertising or publicity relating to the software without the specific, '
        'prior written permission of Sam Leffler and Silicon Graphics. THE SOFTWARE IS PROVIDED "AS-IS" AND '
        'WITHOUT WARRANTY OF ANY KIND, EXPRESS, IMPLIED OR OTHERWISE, INCLUDING WITHOUT LIMITATION, ANY WARRANTY OF '
        'MERCHANTABILITY OR FITNESS FOR A PARTICULAR PURPOSE. IN NO EVENT SHALL SAM LEFFLER OR SILICON GRAPHICS BE '
        'LIABLE FOR ANY SPECIAL, INCIDENTAL, INDIRECT OR CONSEQUENTIAL DAMAGES OF ANY KIND, OR ANY DAMAGES '
        'WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER OR NOT ADVISED OF THE POSSIBILITY OF '
        'DAMAGE, AND ON ANY THEORY OF LIABILITY, ARISING OUT OF OR IN CONNECTION WITH THE USE OR PERFORMANCE OF '
        'THIS SOFTWARE.\n\n'
        'Little CMS: Copyright (c) 2023 Marti Maria Saguer.\n\n$_mitPermission',
  ),
  BundledLicenseNotice(
    name: 'Adobe font data (CFF, AFM, glyph list)',
    licence: 'BSD-3-Clause, APAFML',
    usedFor: 'Dovo\'s own font engine: the predefined CFF strings, encodings and charsets, the metrics of the '
        'standard 14 PDF fonts, and glyph names for text in PDFs and fonts',
    platforms: {TargetPlatform.iOS},
    text: 'Dovo\'s font engine uses data from Adobe: the standard strings, predefined encodings and predefined '
        'charsets of Adobe Technical Note #5176, The Compact Font Format Specification (Copyright 1996, 1998, '
        '2000, 2003 Adobe Systems Incorporated); the Adobe Glyph List, the Adobe Glyph List For New Fonts and the '
        'ITC Zapf Dingbats Glyph List (https://github.com/adobe-type-tools/agl-aglfn); and the Core 14 AFM files. '
        'The engine is Dovo\'s own code.\n\n'
        'Adobe Glyph List, Adobe Glyph List For New Fonts and ITC Zapf Dingbats Glyph List: Copyright 2002-2019 '
        'Adobe (http://www.adobe.com/).\n\n'
        'Redistribution and use in source and binary forms, with or without modification, are permitted provided '
        'that the following conditions are met:\n\n'
        'Redistributions of source code must retain the above copyright notice, this list of conditions and the '
        'following disclaimer.\n\n'
        'Redistributions in binary form must reproduce the above copyright notice, this list of conditions and the '
        'following disclaimer in the documentation and/or other materials provided with the distribution.\n\n'
        'Neither the name of Adobe nor the names of its contributors may be used to endorse or promote products '
        'derived from this software without specific prior written permission.\n\n'
        'THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR IMPLIED '
        'WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A '
        'PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY '
        'DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, '
        'PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) '
        'HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING '
        'NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE '
        'POSSIBILITY OF SUCH DAMAGE.\n\n'
        'Core 14 AFM files: Copyright (c) 1985, 1987, 1988, 1989, 1990, 1991, 1992, 1993, 1997 Adobe Systems '
        'Incorporated. All Rights Reserved. Helvetica and Times are trademarks of Linotype-Hell AG and/or its '
        'subsidiaries. ITC Zapf Dingbats is a registered trademark of International Typeface Corporation.\n\n'
        'This file and the 14 PostScript(R) AFM files it accompanies may be used, copied, and distributed for any '
        'purpose and without charge, with or without modification, provided that all copyright notices are '
        'retained; that the AFM files are not distributed without this file; that all modifications to this file '
        'or any of the AFM files are prominently noted in the modified file(s); and that this paragraph is not '
        'modified. Adobe Systems has no responsibility or obligation to support the use of the AFM files.\n\n'
        'Modification: Dovo does not include the AFM files themselves. It includes the metrics read from them '
        '(global font metrics, glyph widths and bounding boxes, built-in encodings and kerning pairs), converted '
        'to Dovo\'s own compact tables.',
  ),
  BundledLicenseNotice(
    name: 'Unicode Character Database',
    licence: 'Unicode-3.0',
    usedFor: 'Dovo\'s own text shaping: the script, combining class, mirroring and composition of each '
        'character',
    platforms: {TargetPlatform.iOS},
    text: 'Dovo\'s font engine includes tables derived from the Unicode Character Database 17.0.0 '
        '(https://www.unicode.org/Public/17.0.0/ucd/). The engine is Dovo\'s own code.\n\n'
        'UNICODE LICENSE V3\n\n'
        'COPYRIGHT AND PERMISSION NOTICE\n\n'
        'Copyright © 1991-2026 Unicode, Inc.\n\n'
        'NOTICE TO USER: Carefully read the following legal agreement. BY DOWNLOADING, INSTALLING, COPYING OR '
        'OTHERWISE USING DATA FILES, AND/OR SOFTWARE, YOU UNEQUIVOCALLY ACCEPT, AND AGREE TO BE BOUND BY, ALL OF '
        'THE TERMS AND CONDITIONS OF THIS AGREEMENT. IF YOU DO NOT AGREE, DO NOT DOWNLOAD, INSTALL, COPY, '
        'DISTRIBUTE OR USE THE DATA FILES OR SOFTWARE.\n\n'
        'Permission is hereby granted, free of charge, to any person obtaining a copy of data files and any '
        'associated documentation (the "Data Files") or software and any associated documentation (the '
        '"Software") to deal in the Data Files or Software without restriction, including without limitation the '
        'rights to use, copy, modify, merge, publish, distribute, and/or sell copies of the Data Files or '
        'Software, and to permit persons to whom the Data Files or Software are furnished to do so, provided that '
        'either (a) this copyright and permission notice appear with all copies of the Data Files or Software, '
        'or (b) this copyright and permission notice appear in associated Documentation.\n\n'
        'THE DATA FILES AND SOFTWARE ARE PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, '
        'INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND '
        'NONINFRINGEMENT OF THIRD PARTY RIGHTS.\n\n'
        'IN NO EVENT SHALL THE COPYRIGHT HOLDER OR HOLDERS INCLUDED IN THIS NOTICE BE LIABLE FOR ANY CLAIM, OR '
        'ANY SPECIAL INDIRECT OR CONSEQUENTIAL DAMAGES, OR ANY DAMAGES WHATSOEVER RESULTING FROM LOSS OF USE, DATA '
        'OR PROFITS, WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF OR IN '
        'CONNECTION WITH THE USE OR PERFORMANCE OF THE DATA FILES OR SOFTWARE.\n\n'
        'Except as contained in this notice, the name of a copyright holder shall not be used in advertising or '
        'otherwise to promote the sale, use or other dealings in these Data Files or Software without prior '
        'written authorization of the copyright holder.',
  ),
  BundledLicenseNotice(
    name: 'FreeType',
    licence: 'FTL',
    usedFor: '$_playerLibraries: subtitle fonts',
    text: 'Portions of this software are copyright © The FreeType Project (https://freetype.org). All rights '
        'reserved.\n\nUsed under the FreeType License: https://freetype.org/license.html',
  ),
  BundledLicenseNotice(
    name: 'HarfBuzz',
    licence: 'MIT',
    usedFor: '$_playerLibraries: subtitle text shaping',
    text: 'Copyright © the HarfBuzz authors. https://github.com/harfbuzz/harfbuzz\n\n'
        'Permission is hereby granted, without written agreement and without license or royalty fees, to use, copy, '
        'modify, and distribute this software and its documentation for any purpose, provided that the above '
        'copyright notice and the following two paragraphs appear in all copies of this software.\n\n'
        'IN NO EVENT SHALL THE COPYRIGHT HOLDER BE LIABLE TO ANY PARTY FOR DIRECT, INDIRECT, SPECIAL, INCIDENTAL, OR '
        'CONSEQUENTIAL DAMAGES ARISING OUT OF THE USE OF THIS SOFTWARE AND ITS DOCUMENTATION, EVEN IF THE COPYRIGHT '
        'HOLDER HAS BEEN ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.\n\n'
        'THE COPYRIGHT HOLDER SPECIFICALLY DISCLAIMS ANY WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED '
        'WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE. THE SOFTWARE PROVIDED HEREUNDER IS ON '
        'AN "AS IS" BASIS, AND THE COPYRIGHT HOLDER HAS NO OBLIGATION TO PROVIDE MAINTENANCE, SUPPORT, UPDATES, '
        'ENHANCEMENTS, OR MODIFICATIONS.',
  ),
  BundledLicenseNotice(
    name: 'libpng',
    licence: 'libpng-2.0',
    usedFor: '$_playerLibraries: images',
    text: 'Copyright © 1995-2024 The PNG Reference Library Authors.\n\n'
        'Used under the PNG Reference Library License version 2: http://www.libpng.org/pub/png/src/libpng-LICENSE.txt',
  ),
  BundledLicenseNotice(
    name: 'libxml2',
    licence: 'MIT',
    usedFor: '$_playerLibraries: streaming playlists',
    text: 'Copyright © 1998-2012 Daniel Veillard. All Rights Reserved.\n\n$_mitPermission',
  ),
  BundledLicenseNotice(
    name: 'Mbed TLS',
    licence: 'Apache-2.0',
    usedFor: '$_playerLibraries: secure streams',
    text: 'Copyright The Mbed TLS Contributors.\n\n$_apacheTerms',
  ),
  BundledLicenseNotice(
    name: 'uchardet',
    licence: 'MPL-1.1',
    usedFor: '$_playerLibraries: subtitle character sets',
    text: 'Copyright © the uchardet authors and the Mozilla Foundation. '
        'https://www.freedesktop.org/wiki/Software/uchardet/\n\n'
        'The contents of this library are subject to the Mozilla Public License Version 1.1: '
        'https://www.mozilla.org/MPL/1.1/ Software distributed under the License is distributed on an "AS IS" '
        'basis, WITHOUT WARRANTY OF ANY KIND, either express or implied.',
  ),
  BundledLicenseNotice(
    platforms: {TargetPlatform.iOS, TargetPlatform.android},
    name: 'whisper.cpp and ggml',
    licence: 'MIT',
    usedFor: 'Auto captions: speech recognition',
    text: 'Copyright © 2023-2026 The ggml authors. https://github.com/ggml-org/whisper.cpp\n\n$_mitPermission',
  ),
  BundledLicenseNotice(
    platforms: {TargetPlatform.iOS, TargetPlatform.android},
    name: 'OpenAI Whisper speech models',
    licence: 'MIT',
    usedFor: 'Auto captions; downloaded only if you use it',
    text: 'Copyright © 2022 OpenAI. https://github.com/openai/whisper\n\n$_mitPermission',
  ),
  BundledLicenseNotice(
    platforms: {TargetPlatform.iOS, TargetPlatform.android},
    name: 'Silero VAD',
    licence: 'MIT',
    usedFor: 'Auto captions: finds speech; downloaded only if you use it',
    text: 'Copyright © 2020-present Silero Team. https://github.com/snakers4/silero-vad\n\n$_mitPermission',
  ),
  BundledLicenseNotice(
    platforms: {TargetPlatform.android},
    name: 'AndroidX Media3',
    licence: 'Apache-2.0',
    usedFor: 'Video editor on Android: preview and export',
    text: 'Copyright © The Android Open Source Project. https://github.com/androidx/media\n\n$_apacheTerms',
  ),
  // SQLite: Android bundles public-domain SQLite 3.54.1 compiled in dovo_data; iOS,
  // macOS, Windows, and Linux use the OS SQLite directly.
  BundledLicenseNotice(
    platforms: {TargetPlatform.android},
    name: 'SQLite',
    licence: 'Public domain',
    usedFor: 'Library: Dovo folders and files',
    text: 'SQLite is in the public domain: its authors have dedicated the code to the public domain. '
        'https://sqlite.org/copyright.html',
  ),
  // FIX-S3Q-A2: HOM-25 ships PdfBox-Android (and its Bouncy Castle dependency) in the Android app.
  // S4-W: the S4 PDF tools (HOM-28A…HOM-31A) write with it; its NOTICE (Apache-2.0 §4 d) is shown.
  BundledLicenseNotice(
    platforms: {TargetPlatform.android},
    name: 'PdfBox-Android',
    licence: 'Apache-2.0',
    usedFor: 'Documents on Android: PDF text and search, and the PDF tools (organise pages, merge, annotate, '
        'sign, compress)',
    text: 'Copyright © The Apache Software Foundation and Tom Roush. https://github.com/TomRoush/PdfBox-Android\n\n'
        '$_apacheTerms\n\nNOTICE\n\n$_pdfBoxNotice',
  ),
  BundledLicenseNotice(
    platforms: {TargetPlatform.android},
    name: 'Bouncy Castle',
    licence: 'MIT',
    usedFor: 'Documents on Android: opening protected PDFs and keeping PDF tool results protected (used by PdfBox-Android)',
    text: 'Copyright © 2000-2026 The Legion of the Bouncy Castle Inc. (https://www.bouncycastle.org)\n\n$_mitPermission',
  ),
];

/// The [LicenseRegistry] package name of the app's own interface font.
const String figtreeAppFontLicensePackage = 'Figtree (app font)';

/// Asset key of the Figtree OFL text bundled by dovo_ui_kit.
const String figtreeAppFontLicenseAsset = 'packages/dovo_ui_kit/fonts/OFL.txt';

bool _registered = false;

/// Adds the Figtree app font's OFL-1.1 text to [LicenseRegistry]. The app router calls it (with the
/// editor's `registerContentFontLicenses`) before showing the licences page. Safe to call more than
/// once.
void registerDovoLicenses({AssetBundle? bundle}) {
  if (_registered) return;
  _registered = true;
  final assets = bundle ?? rootBundle;
  LicenseRegistry.addLicense(() async* {
    final String text;
    try {
      text = await assets.loadString(figtreeAppFontLicenseAsset);
    } catch (_) {
      return;
    }
    yield LicenseEntryWithLineBreaks(const [figtreeAppFontLicensePackage], text);
  });
}

/// One row of the page: a component and the text of its licence(s).
@immutable
final class LicenseListItem {
  /// Creates a row.
  const LicenseListItem({required this.name, required this.subtitle, required this.text});

  /// The component name.
  final String name;

  /// Licence and use, or the number of licences.
  final String subtitle;

  /// The full notice.
  final String text;
}

/// Groups registry [entries] by package, sorted by name ignoring case. Packages whose name is one
/// of [dovoBundledNotices] are left out (the explicit notice already lists them).
List<LicenseListItem> groupLicenseEntries(Iterable<LicenseEntry> entries, {TargetPlatform? platform}) {
  final explicit = {for (final n in dovoBundledNotices) n.name.toLowerCase()};
  final target = platform ?? defaultTargetPlatform;
  final texts = <String, List<String>>{};
  for (final entry in entries) {
    final text = entry.paragraphs.map((p) => '${'  ' * p.indent.clamp(0, 8)}${p.text}').join('\n\n').trim();
    if (text.isEmpty) continue;
    for (final package in entry.packages) {
      if (explicit.contains(package.toLowerCase())) continue;
      if (!packageShipsOn(package, target)) continue;
      final list = texts.putIfAbsent(package, () => <String>[]);
      if (!list.contains(text)) list.add(text);
    }
  }
  final names = texts.keys.toList()..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
  return [
    for (final name in names)
      LicenseListItem(
        name: name,
        subtitle: _registrySubtitle(name, texts[name]!.length),
        text: texts[name]!.join('\n\n────────\n\n'),
      ),
  ];
}

String _registrySubtitle(String name, int count) {
  if (name.endsWith('(app font)') || name.endsWith('content font)')) return 'OFL-1.1 · Font';
  return count == 1 ? '1 licence' : '$count licences';
}

/// The open-source licences page (Settings › About › Open-source licences).
class DovoLicencesScreen extends StatefulWidget {
  /// Creates the page; [licenseSource] defaults to [LicenseRegistry.licenses] (tests pass their own).
  const DovoLicencesScreen({super.key, required this.onBack, this.licenseSource});

  /// Leaves the page.
  final VoidCallback onBack;

  /// Where the registry entries come from.
  final Stream<LicenseEntry> Function()? licenseSource;

  @override
  State<DovoLicencesScreen> createState() => _DovoLicensesScreenState();
}

/// The notices of libmpv and the libraries built into it: none of them is in the iOS app, which
/// plays with Dovo's own native engine (dav1d stays: the iOS app uses it on its own for AV1).
const Set<String> libmpvBundleNotices = {
  'mpv', 'FFmpeg', 'FriBidi', 'libass', 'FreeType', 'HarfBuzz', 'libpng', 'libxml2', 'Mbed TLS', //
  'uchardet',
};

/// The notices that apply to the app on [platform]: each notice's own platforms, and on iOS none
/// of [libmpvBundleNotices].
List<BundledLicenseNotice> bundledNoticesFor(TargetPlatform platform) => [
      for (final n in dovoBundledNotices)
        if ((n.platforms?.contains(platform) ?? true) &&
            (platform != TargetPlatform.iOS || !libmpvBundleNotices.contains(n.name)))
          n,
    ];

/// Whether the package licence [name] (from the licence registry) ships on [platform]: Flutter
/// registers every package of the dependency graph, including other platforms' implementations
/// (`…_android`, `…_windows`, `media_kit_libs_linux`, desktop window managers), which the app on
/// [platform] never contains.
bool packageShipsOn(String name, TargetPlatform platform) {
  final lower = name.toLowerCase();
  const platformWords = {
    TargetPlatform.android: 'android',
    TargetPlatform.iOS: 'ios',
    TargetPlatform.macOS: 'macos',
    TargetPlatform.windows: 'windows',
    TargetPlatform.linux: 'linux',
  };
  for (final MapEntry(key: other, value: word) in platformWords.entries) {
    if (other == platform) continue;
    if (RegExp('(^|[_-])$word([_-]|\$)').hasMatch(lower)) return false;
  }
  const desktopOnly = {'window_manager', 'screen_retriever', 'tray_manager', 'hotkey_manager'};
  final mobile = platform == TargetPlatform.iOS || platform == TargetPlatform.android;
  if (mobile && desktopOnly.contains(lower)) return false;
  // Web implementations never ship in the apps.
  if (RegExp(r'(^|[_-])web([_-]|$)').hasMatch(lower)) return false;
  return true;
}

class _DovoLicensesScreenState extends State<DovoLicencesScreen> {
  // Built per page, not once per isolate: the notices depend on the platform.
  final List<LicenseListItem> _bundled = [
    for (final n in bundledNoticesFor(defaultTargetPlatform))
      LicenseListItem(name: n.name, subtitle: '${n.licence} · ${n.usedFor}', text: n.text),
  ];

  final List<LicenseEntry> _entries = [];
  List<LicenseListItem> _registry = const [];
  StreamSubscription<LicenseEntry>? _subscription;
  bool _loading = true;
  final Set<String> _open = {};

  @override
  void initState() {
    super.initState();
    final source = widget.licenseSource ?? () => LicenseRegistry.licenses;
    try {
      _subscription = source().listen(
        _entries.add,
        onError: (Object _) {},
        onDone: _finish,
        cancelOnError: false,
      );
    } catch (_) {
      _loading = false;
    }
  }

  void _finish() {
    if (!mounted) return;
    setState(() {
      _registry = groupLicenseEntries(_entries);
      _loading = false;
    });
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }

  void _toggle(String key) => setState(() => _open.contains(key) ? _open.remove(key) : _open.add(key));

  @override
  Widget build(BuildContext context) {
    final items = <Widget Function()>[
      // Its capitals, not its line box, sit dovoInnerTopInset under the bar.
      () => const LeadingSpaceTrim.toFirstText(child: _Intro()),
      () => const DovoLibrarySectionHeader('Included in Dovo', topSpacing: DovoSpacing.section),
      for (final item in _bundled) () => _row('bundled:${item.name}', item),
      () => const DovoLibrarySectionHeader('Fonts and Flutter packages'),
      if (_loading)
        () => const Padding(
              padding: EdgeInsets.symmetric(vertical: DovoSpacing.md),
              child: Text('Loading the package licences…', style: DovoTextStyles.caption),
            )
      else if (_registry.isEmpty)
        () => const Padding(
              padding: EdgeInsets.symmetric(vertical: DovoSpacing.md),
              child: Text('No package licences were found.', style: DovoTextStyles.caption),
            ),
      for (final item in _registry) () => _row('package:${item.name}', item),
    ];

    return Scaffold(
      backgroundColor: DovoColors.background,
      body: DovoLibraryFrame(
        topBar: DovoLibraryTopBar(
          title: 'Open-source licences',
          subtitle: 'Open-source software we use',
          onBack: widget.onBack,
        ),
        body: LayoutBuilder(
          builder: (context, constraints) {
            final insets = DovoSpacing.pageInsets(constraints.maxWidth);
            // The rows sit on the page, not in a card: they reach over the gutter by their own
            // inset, so their text lines up with the intro and the section headers (owner
            // 2026-12-03).
            return DovoRowBleed(
              padding: insets.left,
              child: DovoFrameScrollView.builder(
                padding: insets.copyWith(
                  top: dovoInnerTopInset,
                  bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl,
                ),
                itemCount: items.length,
                itemBuilder: (context, index) => items[index](),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _row(String key, LicenseListItem item) {
    final open = _open.contains(key);
    return _LicenseRow(key: ValueKey(key), item: item, open: open, onTap: () => _toggle(key));
  }
}

class _Intro extends StatelessWidget {
  const _Intro();

  @override
  Widget build(BuildContext context) {
    return Text(
      'Dovo is built with open-source software, fonts and models. Each one is listed here with its '
      'licence. Tap one to read it.',
      style: DovoTextStyles.bodySecondary.copyWith(height: 1.45),
    );
  }
}

class _LicenseRow extends StatelessWidget {
  const _LicenseRow({super.key, required this.item, required this.open, required this.onTap});

  final LicenseListItem item;
  final bool open;
  final VoidCallback onTap;

  static const TextStyle _textStyle = TextStyle(fontSize: 13, height: 1.5, color: DovoColors.textSecondary);

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // One node: the row's button with its expanded state ("mpv, LGPL… · Video player, collapsed").
        MergeSemantics(
          child: Semantics(
            expanded: open,
            child: DovoLibraryRow(
              title: item.name,
              titleMaxLines: 2,
              subtitle: item.subtitle,
              subtitleMaxLines: 3,
              trailing: DovoIcon(open ? DovoIcons.chevronUp : DovoIcons.chevronDown, size: 20, color: DovoColors.chevron),
              onTap: onTap,
            ),
          ),
        ),
        if (open)
          Padding(
            padding: const EdgeInsets.only(top: DovoSpacing.xs, bottom: DovoSpacing.md),
            child: Text(item.text, style: _textStyle),
          ),
        const DovoRowDivider(indent: 0),
      ],
    );
  }
}
