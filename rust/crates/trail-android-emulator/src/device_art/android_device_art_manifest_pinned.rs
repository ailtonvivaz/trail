//! Every file of every device in Android Studio's device art at the pinned AOSP commit, with its
//! size and SHA-256, the same list `scripts/generate-android-device-art-manifest.py` writes.
//! AOSP platform/tools/adt/idea @ 30f686a037f486d5feb8388ed5a74b896b962e50, artwork/resources/device-art-resources: 61 devices,
//! 177 files.

pub(super) const COMMIT: &str = "30f686a037f486d5feb8388ed5a74b896b962e50";

/// One file of a device: `(path, byte count, sha256)`.
pub(super) type PinnedFile = (&'static str, usize, &'static str);

/// `(device, [file])`.
pub(super) const DEVICES: &[(&str, &[PinnedFile])] = &[
    (
        "automotive_1024",
        &[
            ("back.png", 168399, "9357ad91f2c413ad745572d089c256f08476519761615bafb47c329757925df0"),
            ("fore.png", 316385, "d108a8e3761e3a63e050e86bc81f95408a9e323868786ea17001160104d2897f"),
            ("layout", 341, "a4581d4e1f237c1fa2f9f7f331b2be03842d5b83e7a055cd185f593a709a5a52"),
        ],
    ),
    (
        "automotive_landscape",
        &[
            ("back.png", 9525, "d13e42ea261bbd5f94faf70b73746dc3d259c9ff75e484453f13b250e0caaeed"),
            ("layout", 920, "adc5af294a0f05f196c5ec6f8f4e0f3f23a740f7dc9264a8c88c9fb045a3ebcc"),
        ],
    ),
    (
        "automotive_large_portrait",
        &[
            ("back.png", 17779, "f31c3037af30566ad2ddad55835b32d6db7999129503403ba9706b334017a348"),
            ("layout", 939, "5055d1265fe56f55ca4a95a3920af190b2a64fb7f5a303f7cbbd184df987f60c"),
        ],
    ),
    (
        "automotive_ultrawide_cutout",
        &[
            ("back.png", 29865, "cf7d8e2b16e5001713e8b9728f4637726145d2829ed3f4dc064b93e98d9b61a6"),
            ("layout", 942, "6741d968a94b81cf33022361d8159e0686cc3e4b583ed6ba9049c3074b601da6"),
        ],
    ),
    (
        "galaxy_nexus",
        &[
            ("layout", 362, "98dffaaf43f48b54a3a108a1d3a589e9645913cd8dba75fad70b561ac0b2943e"),
            ("port_back.webp", 35360, "cdf51ac705961c5c986dbb029b846d3f79e2d17bb4456fcc86792107ca4d10f2"),
        ],
    ),
    (
        "nexus_10",
        &[
            ("layout", 365, "295dba1ad728ecf8102dc78e70bd1ddc078e5f68110a79fb32b281a4880b8cff"),
            ("port_back.webp", 167838, "b1cd327d4793e4bd965a003e3e40f7cd4900b32c74fff195dbc7c9f69d7d340c"),
        ],
    ),
    (
        "nexus_4",
        &[
            ("layout", 362, "3c3cdece4eaa878ba0f9a7dab4572831f9bfe4dfb415c1eaf556fce0a109426d"),
            ("port_back.webp", 125250, "db037290f8ee55cda0aeda9b43f75c1ca2c9cc5518701ac3c3958d23a3e8ba21"),
        ],
    ),
    (
        "nexus_5",
        &[
            ("layout", 364, "d5ff64584503fdf622efe16559efab10b9a3257b2b6bebdd6c7b0577fe190c48"),
            ("port_back.webp", 243118, "2fae13571501f44ecd434e870b309c8056ed783351995f9de2a51b4c4720ee61"),
        ],
    ),
    (
        "nexus_5x",
        &[
            ("layout", 364, "a9f02098dc2a9db4732e66a92e778803dc0be6efffc4ce577d0e47b1f955cc22"),
            ("port_back.webp", 79028, "728b0dc2213e4fcc12a48e6963da21a349b36ad73bdc76338467829bf36ce94a"),
        ],
    ),
    (
        "nexus_6",
        &[
            ("layout", 364, "7a9613a973f6e5122791c6522cc83b7982a32ae36926622c3c05e57db66e0a79"),
            ("port_back.webp", 83500, "342ed27f3c5e97bd5da3ae745787dd87b9879219cc417a613e7fb567075a467d"),
        ],
    ),
    (
        "nexus_6p",
        &[
            ("layout", 364, "52770bc7f380cc633b9d5974cc65d98de5efb3412acf6e4b9d98534ddf9c6993"),
            ("port_back.webp", 120050, "c461790a159402cb8a5c8ae4db3aaf28df58b5e4de0dbdfe57e9b4ba01975441"),
        ],
    ),
    (
        "nexus_7",
        &[
            ("layout", 364, "5175c83eb1d86c464218951a2873f0d28153f27bbba30dea906a1da1255d4f54"),
            ("port_back.webp", 35268, "9d89b273cb63557bcfafeefd7908679e1fb64bdd52101852062ff096f5200384"),
        ],
    ),
    (
        "nexus_7_2013",
        &[
            ("layout", 365, "d1400e120e2a8c3d22de6af84283d8a774e081c8b95e0fe3cc322deb14af1d6d"),
            ("port_back.webp", 39238, "444b5aa63f252935fe24b8ad1f2debfb70a528e6c69e969035d6730a255876ed"),
        ],
    ),
    (
        "nexus_9",
        &[
            ("layout", 364, "26fd7abbbd94577a684346ab7c9aac7e5c222b2391a3eb53c0d7c9230d420eec"),
            ("port_back.webp", 85094, "d0019e020c092e0f86324ba412c6aaab17b574397ad5bfdaf8cf96c2101faea9"),
        ],
    ),
    (
        "nexus_one",
        &[
            ("button.png", 555, "aa0b3b4e91c8c8c2b5ac40f2046bfc3e5310e17d6cde2e5342c48abac8c979cc"),
            ("layout", 922, "f4991dd35d80df9c55da27e406c1b88ded7407ddff475dacbb4bc7ebd12e3747"),
            ("port_back.webp", 97732, "8fb99f88468e621a924fcc19523609746754e939b915f20e157237849d82f1a6"),
            ("power.png", 488, "d9c3e3ff247170c7caa1c0a58412d698e06b9c3e7b5070a8e4b666ef16e1bd0b"),
            ("volume_down.png", 442, "7429e09367c97adde2d4d632b82895a1214c40c171653386a4977750c576bf75"),
            ("volume_up.png", 564, "70908554462751879eb3606ebb95c229bc776dfafc6dd1f2ed3db13a6c0f115f"),
        ],
    ),
    (
        "nexus_s",
        &[
            ("button.png", 555, "aa0b3b4e91c8c8c2b5ac40f2046bfc3e5310e17d6cde2e5342c48abac8c979cc"),
            ("layout", 925, "7b0e7010bc69ef5a8af273b1f3987be893aa4b71bc22ae9f0d2a4cb967a2961d"),
            ("port_back.webp", 40068, "22fb813784aec996cfc936de3d1e6f058ef8137ade1a26a048e0f187fa3e351e"),
            ("power.png", 552, "ae90eda27cbd0a67e5675175429b6e1528757aec8ae11145e1a074d750b67867"),
            ("volume_down.png", 442, "7429e09367c97adde2d4d632b82895a1214c40c171653386a4977750c576bf75"),
            ("volume_up.png", 564, "70908554462751879eb3606ebb95c229bc776dfafc6dd1f2ed3db13a6c0f115f"),
        ],
    ),
    (
        "pixel",
        &[
            ("layout", 364, "45e16167b9902f2ce088f19b72c6c4681313abeb4b6803448a359d8b177f2318"),
            ("port_back.webp", 232142, "95481142838dbceff8a8ad5a0506cc2454b9d4ac12a6fe5b9848835b8ba42fb4"),
        ],
    ),
    (
        "pixel_10",
        &[
            ("back.webp", 216602, "40b5a80d374bbd1160db38612dbdd2c9c053124d705530e4025640831354144c"),
            ("layout", 443, "fa856e1054696fef3a30a914461becac4aa7751f17a19e5d7861ff68eacf2cda"),
            ("mask.webp", 13510, "c707fc9497744c9d3b3a3d255821eb8321606f24e120ce9b554934567ad7df41"),
        ],
    ),
    (
        "pixel_10_pro",
        &[
            ("back.webp", 150860, "e21487b8a953f84c685478f609747bb8c3c51350451d1152594746fe41aa7903"),
            ("layout", 443, "083d24d0c42a0e3b13c0d44ad70921109d33e6764f41e3440d0d538e9551476b"),
            ("mask.webp", 21108, "b47546422e36fa002dc174dc204cd166eef9d5c2b6b79fcd5fbedfcf0121c31f"),
        ],
    ),
    (
        "pixel_10_pro_fold",
        &[
            ("closed/back.webp", 146464, "f935d250955e45094202661abc381158f7f54ef7e70f6d6224f03f87d715ac5c"),
            ("closed/layout", 443, "429b83a82bb2dd1cd8c1f467282eefaad38f63636a2a1836567a3bf5adf51232"),
            ("closed/mask.webp", 7566, "d1a702ae5fd9d2dcc0bf70775c9c1221c78cd54cd5bc81a4c68ecae4d9f9b8e2"),
            ("default/back.webp", 123008, "e81e502e6f0ddccd88ab8bd517defaea46b346fdadb05c10fa918ec3b5b401e7"),
            ("default/layout", 403, "c364d549ed818357241563e4bf2db18a66e6127311e0a5ca65115128e6da2d66"),
            ("default/mask.webp", 12720, "e1f480353b9f8edd7f4285d74914ee1fedb3aa2a44027481a9d2f9de35225a19"),
        ],
    ),
    (
        "pixel_10_pro_xl",
        &[
            ("back.webp", 154626, "fc48dbc8140a5fff31bd5b0106858286d239a9d7e0f429b316678e733a7d224c"),
            ("layout", 444, "06be35ed54705835df6ff75d12239f968a5dcb6867d04df891725a545863e9be"),
            ("mask.webp", 22454, "b13940dc9f6f1b4c4f7690f7aaf278cf289f034bf2be8f5c05f308c5c5a296e4"),
        ],
    ),
    (
        "pixel_10a",
        &[
            ("back.webp", 174794, "57ad27e14cd71c980913876118408954569ab6e4a985608266a1a5b1b38f543e"),
            ("layout", 443, "a69bd45323f7b299242483f87493936b56098631fb40e48da6d645d294712a13"),
            ("mask.webp", 14330, "fdb07c5c8f617906b0c80bdde2d977f2e8f985f1230e1193b055888b9cc695c2"),
        ],
    ),
    (
        "pixel_2",
        &[
            ("layout", 364, "5d53ec8bfb43ad87c2789ff6eeab490c071b07c5f22d6bb065e83fafd54daf24"),
            ("port_back.webp", 199174, "b51f0031ca0c49146a2ce829e360867423126d0aad8a1c882f2a5ebcff0b43c6"),
        ],
    ),
    (
        "pixel_2_xl",
        &[
            ("layout", 434, "38cbf0a2f4cd62f84b10a2ed756ed7aa885151c12d35fbfa11471328317faeb5"),
            ("port_back.webp", 261028, "d3d662e5e1e3662d9f0fcc27302ce1e3f75ae7f51463e120eabb8dde4c0f4d86"),
            ("round_corners.webp", 812, "5446bb15bf89c24a834189fb42edb5aee686c1478cff16edd9fd9a674993955c"),
        ],
    ),
    (
        "pixel_3",
        &[
            ("layout", 417, "6facd7b553b2af3faa3514399002d46a5416eb8ebc330cc19ceeb87daf66a374"),
            ("port_back.webp", 276176, "c77ad65a1cc0e3d9b6670cd5b5371d4326789debdc474d9b9df8b6378a33dad1"),
            ("round_corners.webp", 1822, "02d818d833da830e61ac1630c041c6a50d94fbe0e1132ced31c0c6476d875486"),
        ],
    ),
    (
        "pixel_3_xl",
        &[
            ("layout", 435, "e5edc820f361b6e67dc9f320591a1f462e258b0814091c3d7bb33f9be4abdb6c"),
            ("port_back.webp", 445734, "b8b3a8bd92b723dadcacdd7959e3776d646bc595cc0940ad04c0af6d25f538e0"),
            ("round_corners.webp", 25060, "dea7617f3312d3dfbdf83e2a96b2ced263a1461aa69dc94a688e58097d2f3731"),
        ],
    ),
    (
        "pixel_3a",
        &[
            ("layout", 419, "c0506c16469d659b53d1864cea17d6df165d88ef1617f1a9972c3684f933521e"),
            ("port_back.webp", 334842, "d4876577aa45a719df0a97425ade3b443f02b832d46f47c6df924d36786f64af"),
            ("rounded_corners.webp", 1454, "b8a8bfc7c7f826b15ffe7d41e9501286f5326f07dac92d011e2aa4c6c9ba5300"),
        ],
    ),
    (
        "pixel_3a_xl",
        &[
            ("layout", 419, "d95ed5521e3edc09166892b3090b1f098da3ab7752628fcebca8f40f05e60d04"),
            ("port_back.webp", 251780, "ef13b22f67318fd26f4a5018f7163b259ede7ca2bcbf2de1fe9cec0b71429d63"),
            ("rounded_corners.webp", 1516, "84bf12099b18a21dcb980c428029bbb34a4b6f4923591947aae96750d1f462bd"),
        ],
    ),
    (
        "pixel_4",
        &[
            ("back.webp", 257438, "5244b35336353fad4f07d226af991d17ac99038f55be5706062ee3624ce62efb"),
            ("layout", 422, "adb9d4cc3d1943ebffe78d78293b77a59efa8a5d411c5e2a2d74498c76ab6e1a"),
            ("mask.webp", 2498, "de23ff9ec35c355c5a6fc741e90dcdac14cae9687b24327db49bb9ff864631e7"),
        ],
    ),
    (
        "pixel_4_xl",
        &[
            ("back.webp", 523278, "d4a357626623e4075e277027cbd54cedbb944034daac402a1892737ad2821ea8"),
            ("layout", 422, "8c9f149dd25d02d34deee017ffe09e14d8b9467dee52ead3d1d07878a1644b18"),
            ("mask.webp", 3542, "07fabded7f2f92d4afcbe1be2d6e183d32052a5c93f632bb19f8f1dadfd67a3d"),
        ],
    ),
    (
        "pixel_4a",
        &[
            ("back.webp", 152074, "0e625ed165a3ed1fb1f11df9f13cd0624b8dce74976e8353d56c8d75a95c9ca7"),
            ("layout", 420, "b838993582afb1ad87216a73a42f64f3afb0f056689a777cd88f19c1e1c81305"),
            ("mask.webp", 7404, "abb352cefba43422c1b36a61b3f2667519959c9f6de705ecc9d6c3f74479b5af"),
        ],
    ),
    (
        "pixel_4a_5g",
        &[
            ("back.webp", 152074, "0e625ed165a3ed1fb1f11df9f13cd0624b8dce74976e8353d56c8d75a95c9ca7"),
            ("layout", 420, "b838993582afb1ad87216a73a42f64f3afb0f056689a777cd88f19c1e1c81305"),
            ("mask.webp", 7404, "abb352cefba43422c1b36a61b3f2667519959c9f6de705ecc9d6c3f74479b5af"),
        ],
    ),
    (
        "pixel_5",
        &[
            ("back.webp", 180000, "0fc5ada16caa45ee403e82563d4f5ccbdb822eddbf1d8bb77f858e778a585798"),
            ("layout", 420, "57ffc2577431a74bfa9c2040ff6840c05744dc101872d7865a9ca304f3c209cb"),
            ("mask.webp", 5806, "86dfd11e52e908cce1ad21df3292a36a996240242eb1b46099695b20084d3746"),
        ],
    ),
    (
        "pixel_6",
        &[
            ("back.webp", 189888, "e09d63e42b034476d3a5a6db7f9a2f6e09565467db5c2c632c1ac28af82b73f3"),
            ("layout", 420, "29eb8dbfa067acba32ee073f3d9c17d819a8bbf7c262442bfedad7e9a3630649"),
            ("mask.webp", 6562, "d9624326d4bd14e0103452463dae09fad7bf06913e7a3440d7d0652c0ab76b5c"),
        ],
    ),
    (
        "pixel_6_pro",
        &[
            ("back.webp", 193722, "a4288119d3bcdc06b2f4d62f7680b8430beadda612ec34e211e3569cb465c0ee"),
            ("layout", 420, "057f5b2c33766d7cdf0467f5c400ff0c6e3458e7b1e16f10c14e75978239c7e2"),
            ("mask.webp", 11184, "0c10d02472636e26a4a7f25431c3ae39f2aa9245ff4334676cf4db58d9624cd5"),
        ],
    ),
    (
        "pixel_6a",
        &[
            ("back.webp", 150652, "edb58e39eaef6e565e5c878293e868a77e60d8755c90dcc2bcc7b2a4dfeda9c6"),
            ("layout", 420, "c704a66cb8da8c8c1f38f9c4f7d6f95fbf08e77d20283d56724fb01cf924340b"),
            ("mask.webp", 6358, "36c30872fd35ad0453304e5b87c43c7a56d4c157c5ba9df1ea25102ba90da379"),
        ],
    ),
    (
        "pixel_7",
        &[
            ("back.webp", 171528, "90c2aa5af3931c37366f519befa9e3565bdcb28542071f0920e123a3c551f4a6"),
            ("layout", 420, "25a6c319f5e8ad399c5ffdae5895149e59e7cfe8e2ba5652ed6ec6143572b375"),
            ("mask.webp", 5884, "f8502556c018bcbeffaace4dd0fa79c857ffbabdb41cb7263e71657f13ed4215"),
        ],
    ),
    (
        "pixel_7_pro",
        &[
            ("back.webp", 150444, "f3897119c111de02d97eb7f1098cc18d7d49ca7dc931fd32d1b545c6b267cbec"),
            ("layout", 420, "dff0ae00c7e9d2236aaad4934ad156a488ae952cfdc0e0d02487178326271179"),
            ("mask.webp", 7910, "eee189c513add4f4295f7c48fa19c8cbfa7ef921cfed6f218a79a731358f861c"),
        ],
    ),
    (
        "pixel_7a",
        &[
            ("back.webp", 232034, "0bdfa8d4594f7ab5f5f56e90d12398b92d8d3f8144a5b8b32deb456665d15c57"),
            ("layout", 420, "02e570418a782116a50287abec64b3cfc1b8af8fe577b1f5fae9bb43f14ea94e"),
            ("mask.webp", 4940, "2525b8336d844cd8e8a47501afa4986afc9a33dc003c9972aaae88f2496976ce"),
        ],
    ),
    (
        "pixel_8",
        &[
            ("back.webp", 245422, "bcf45f3011cebab4f32c6104954359d474ebb884df195a762bf70a43d2536723"),
            ("layout", 420, "55a41af64bf950aaa69a6ce6a30d6a764347eecd7ef465e42258597e2e65d6d1"),
            ("mask.webp", 9270, "68aa7cc1df5b81c8e4e64c536a38410348e909577a833a6869b9e67065058e73"),
        ],
    ),
    (
        "pixel_8_pro",
        &[
            ("back.webp", 150950, "dcd52899d29f057f6c28333f4afa3e47be38e08eb328a00fd8291009b49771db"),
            ("layout", 420, "021a57835575460edb9ea3ccb0f42d68437103667c68084c5af219656d77aee4"),
            ("mask.webp", 9280, "cb140e5dd92fa18216b4859dd6fc266fac62da03f2d4168cdbb948eec744b7bc"),
        ],
    ),
    (
        "pixel_8a",
        &[
            ("back.webp", 177546, "99e1dabd05ce884f7a24bf79a7c8cb34d3b96b1dc513b8c7801dbf9feb1007f5"),
            ("layout", 420, "3371746a4a73cf420baa2d6f01af756cbd4c2647230027eca022e56dba25b993"),
            ("mask.webp", 9270, "68aa7cc1df5b81c8e4e64c536a38410348e909577a833a6869b9e67065058e73"),
        ],
    ),
    (
        "pixel_9",
        &[
            ("back.webp", 96204, "d8ed1bcf314de2c293ee7ba7744349fa9233d24d47798189f9660369cae16f2d"),
            ("layout", 443, "fd024b14e9d7c38042be3d2bd4dad0e93fb3d6cfe0e1884a1d15d23063103e4a"),
            ("mask.webp", 12694, "6f4fb00c5147da694c4d0b3c45c0b580db94b81b77528985b6f30e4c944f1ac4"),
        ],
    ),
    (
        "pixel_9_pro",
        &[
            ("back.webp", 93122, "f4f11252c4b97eadcfc82178fd56f8f73aa088036055ed040879a30e8854b715"),
            ("layout", 444, "c1c8ec185ef5c64082f94eb3b5937a3e788d3ee74e98fd072cdc28c9e71f79c7"),
            ("mask.webp", 13588, "c1c2f5575e9c51a68b0e470e769e6058c65b2a7b64c696b0312871b221288c8b"),
        ],
    ),
    (
        "pixel_9_pro_fold",
        &[
            ("closed/back.webp", 116628, "1f2c18b68e591ba8d98a019e02919f2b13a9b8e43ae756cd7f9ad865544b13d5"),
            ("closed/layout", 443, "5aea7d9189479c1081454e6bfa633027a449e48f889e26429d3b682780dc2154"),
            ("closed/mask.webp", 7620, "80b0fba132e863bd44fcaa98f0a8549ae765dac028a18528180bdd7980ed5658"),
            ("default/back.webp", 126768, "3732758960b0beca3ef4a5a7f865f3e10505b6735291ca6fb72130986fe1f02f"),
            ("default/layout", 403, "fb9785de6e06dba0a748b98a37ab7c0106222337d590992f8014902bcfff036f"),
            ("default/mask.webp", 8128, "301cf15d986bab4664d09249ec8dd661e47c2eda06f0fb5a9859f2c6d2ad10ce"),
        ],
    ),
    (
        "pixel_9_pro_xl",
        &[
            ("back.webp", 99652, "c8b43443d7e4512937feb0d613bcdf8b4f35f828f1c88c08c1e762bf2674cf7c"),
            ("layout", 444, "d69eff621c95658d0af8c8b9fd129f934f513ad38f762966953bb572223b9d8c"),
            ("mask.webp", 13548, "252672b62f74d9a46df58d22c2afb3ad26a57bfdac1a1a21f3bf7984c998188f"),
        ],
    ),
    (
        "pixel_9a",
        &[
            ("back.webp", 134514, "98fc6720ef77a1b4cf501ebda129dcf2f0469053417683ffa5bc39cac71f2321"),
            ("layout", 443, "f49e0c6ad5ded30b091a60a9f8f2d75281bb5d82e94342ff937abe1a7faf0768"),
            ("mask.webp", 10340, "d532bf2e5cb0b8fee440098e9972cef69f470bac568aed9968770483150ee1c3"),
        ],
    ),
    (
        "pixel_c",
        &[
            ("layout", 365, "b199e0c09489248b015c3f76bfcd3411ab5d783fa0cd74ba191f680f20368d4e"),
            ("port_back.webp", 49318, "8110a6ee3bd047596448f36c42ef41d2e12194121dfd8005a1581773c3c4e778"),
        ],
    ),
    (
        "pixel_fold",
        &[
            ("closed/back.webp", 248524, "51844772ad9dbd7af836f5bf9f29c72a82fe78ffcdd4dd286b3134f98ba1e884"),
            ("closed/layout", 421, "32bc5b2ce371153185f7d3151321933ce2e56fd2b02e3f9d4be05baa2716c773"),
            ("closed/mask.webp", 6672, "62c1d2c45f029c6ffff3afd9845a0ae6cdef8d9fcd7e89d1f1772ed38758f6e1"),
            ("default/back.webp", 518338, "995e19d88824cf6b99c4b3c7fb2f0c362ea15d1ac51e74f57de3012efc00cecc"),
            ("default/layout", 404, "25cc59e6ce8eb0b4ccdfa998505a014032c9b47ec752f34f63a1d5e13e8e3d0a"),
            ("default/mask.webp", 3364, "b24d0e023cef71d2a7fb54e5005da22cea5ab8bfa302fe3d831f331e19881cc5"),
        ],
    ),
    (
        "pixel_silver",
        &[
            ("layout", 364, "344a5a86175c9f255791928559116f67e6839aea9e5be742cff6e31b02e10212"),
            ("port_back.webp", 262774, "5ec917ac31dee053c7040b692ade61dad3d8c8b55d3cbb877ba6ba5adec82e10"),
        ],
    ),
    (
        "pixel_tablet",
        &[
            ("back.webp", 199086, "d692ee75a15ce7222738f4ce0729f5d4035a167ba574fac3c618e40981f6e057"),
            ("layout", 404, "b7bbbf3b6669fa162517553fd01becca4def3b6070c550b25581d59a74ca291e"),
            ("mask.webp", 2488, "c27107c4d52f5eb0b55dd3bc0e376fa5d22d5ab698a796ee32e316180a6124dd"),
        ],
    ),
    (
        "pixel_xl",
        &[
            ("layout", 364, "797df78440cc0ee9a906766167ab87d1b5b08aa1fcbb541562e65ff6f38aa75c"),
            ("port_back.webp", 299304, "d2a15eb4d941024cb31b3ebe9ae1817fead200c51b1ee27cf2e26839a2deef55"),
        ],
    ),
    (
        "pixel_xl_silver",
        &[
            ("layout", 364, "f1005532e9cb6af1fcdc38e80e7e8eabb079bcee48a62aee8c32e8297ac6191d"),
            ("port_back.webp", 521482, "51ff44f5640257e9cf3c41a786518f638f2a3eabec853b3c26814673767f8024"),
        ],
    ),
    (
        "tv_1080p",
        &[
            ("back.png", 71916, "c1b5e481086939f67920d0faa46096a20e9dc1df2309b3db199f15bd7fd01e3c"),
            ("fore.png", 331829, "e8ccb2ee4f1debf6eb545e1c490e12933b6223d1124cedbc803afeadb0d24baf"),
            ("layout", 340, "81d35007e18d38170a5ca60bf09d74413ce33508863f9f26e63a4c528eef4f87"),
        ],
    ),
    (
        "tv_4k",
        &[
            ("back.png", 185031, "d0f5d55d96c14934bbe90172f7e10c6bde076ec3fc9ce32e4f4b5008465bbe74"),
            ("fore.png", 399828, "e3e25d3d9660f6d94acd640f1bd9b94995ec50a5dd49cccc707ac0846ec91ef7"),
            ("layout", 340, "4ba6c03a347aa055a17677df6dd85992359ffbff07aeeacee8fd809ccff0305c"),
        ],
    ),
    (
        "tv_720p",
        &[
            ("back.png", 35812, "90d08a08cba31b07868112b20d17761c223c7999ac44fa5112870e0ae25a45c8"),
            ("fore.png", 149722, "f7974b3b6da10eadbe5c553d6993f8f59d5c1b23e5c44a9ed66f665aac785989"),
            ("layout", 338, "86cdab075b087dc0648dc2bb0c55d2965e8325705569a07e67117834635c34eb"),
        ],
    ),
    (
        "wearos_large_round",
        &[
            ("device_bezel.png", 31546, "cce24ab9505b1a73c34b4d07cfaef55d60d9372a513e372b55b5fe81939bffb6"),
            ("device_mask.png", 23196, "65b6eedcad8e1e08d887d20fcb8e5cf28038f0901513b1c1353bcfd64313d0ed"),
            ("layout", 614, "af545affad0054847a0217134f144d0337b1d94f45d59a0b9d7791f1a9c7aa07"),
        ],
    ),
    (
        "wearos_rect",
        &[
            ("device_bezel.png", 10277, "3ae6c916e0a99fefa64181bfb35830f54aeaefe34abc41d6611ab34d0f2f724d"),
            ("layout", 519, "0c131298277064c3fa49af3a350beda7535579c9de46387745d1dab5c52f7491"),
        ],
    ),
    (
        "wearos_small_round",
        &[
            ("device_bezel.png", 26900, "679c591fb363ff2893f29bfb8eba5ce0835aea7e49c6d80b1557c2c1c73e8e23"),
            ("device_mask.png", 19720, "4c2f6dbd48497fe8907c2e78994e56621a142e0f864f8129f408e500bc6c1007"),
            ("layout", 614, "70685572379d83df668a1f1df15445aae6c45f76a2b78718ac1e0d3517bc9912"),
        ],
    ),
    (
        "wearos_square",
        &[
            ("device_bezel.png", 8459, "d73476cc1109ca9deeab1bce634b00fe747f162dc7cb042f6feac3d0886df02c"),
            ("layout", 517, "ca8e40b375944dbc15b0a18777a439f34dfeccacbfec972d8ee8feda214249a4"),
        ],
    ),
    (
        "wearos_xl_round",
        &[
            ("device_bezel.png", 54065, "d108e427e72e9daa3500b01235362abb4f08e69b40f0217d0ef98a7467b1ca6f"),
            ("device_mask.png", 15352, "ff66e8d744cc1cad087d3b60b0b015c571a6eb4c35fd1ab2382d22e44b7d11e8"),
            ("layout", 614, "a50aacca3facd4a370d78c3e54d3a010b9137c8ec4873a3b8386c8f86b9fcbd0"),
        ],
    ),
];
