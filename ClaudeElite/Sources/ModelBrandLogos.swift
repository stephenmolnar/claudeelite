import SwiftUI
import AppKit

// MARK: - Official model brand marks
//
// Each model family shows its real logo instead of a generic symbol. Marks are
// the canonical single-path brand SVGs, rendered natively via SwiftUI Path so
// they scale and tint without rasterization.

enum ModelBrand {
    case qwen
    case meta
    case mistral
    case deepseek
    case gemma
    case huggingface
    case ollama
    case anthropic
    case xai
    case openrouter
    case zhipu
    case microsoft
    case none

    var pathD: String? {
        switch self {
        case .qwen: return "M23.919 14.545 20.817 9.17l1.47-2.544a.56.56 0 0 0 0-.566l-1.633-2.83a.57.57 0 0 0-.49-.283h-6.207L12.487.402a.57.57 0 0 0-.49-.284H8.732a.56.56 0 0 0-.49.284L5.139 5.775h-2.94a.56.56 0 0 0-.49.284L.077 8.887a.56.56 0 0 0 0 .567L3.18 14.83l-1.47 2.545a.56.56 0 0 0 0 .566l1.634 2.83a.57.57 0 0 0 .49.283h6.205l1.47 2.545a.57.57 0 0 0 .49.284h3.266a.57.57 0 0 0 .49-.284l3.104-5.375h2.94a.57.57 0 0 0 .49-.283l1.634-2.828a.55.55 0 0 0-.004-.568M8.733.686l1.634 2.828-1.634 2.828H21.8L20.164 9.17H7.425L5.63 6.06Zm1.306 19.801-6.205-.002 1.634-2.83h3.265L2.201 6.344h3.267q3.182 5.517 6.367 11.032zm10.124-5.66L18.53 12l-6.532 11.315-1.634-2.83c2.129-3.673 4.25-7.351 6.373-11.028h3.592l3.102 5.374z"
        case .meta: return "M6.915 4.03c-1.968 0-3.683 1.28-4.871 3.113C.704 9.208 0 11.883 0 14.449c0 .706.07 1.369.21 1.973a6.624 6.624 0 0 0 .265.86 5.297 5.297 0 0 0 .371.761c.696 1.159 1.818 1.927 3.593 1.927 1.497 0 2.633-.671 3.965-2.444.76-1.012 1.144-1.626 2.663-4.32l.756-1.339.186-.325c.061.1.121.196.183.3l2.152 3.595c.724 1.21 1.665 2.556 2.47 3.314 1.046.987 1.992 1.22 3.06 1.22 1.075 0 1.876-.355 2.455-.843a3.743 3.743 0 0 0 .81-.973c.542-.939.861-2.127.861-3.745 0-2.72-.681-5.357-2.084-7.45-1.282-1.912-2.957-2.93-4.716-2.93-1.047 0-2.088.467-3.053 1.308-.652.57-1.257 1.29-1.82 2.05-.69-.875-1.335-1.547-1.958-2.056-1.182-.966-2.315-1.303-3.454-1.303zm10.16 2.053c1.147 0 2.188.758 2.992 1.999 1.132 1.748 1.647 4.195 1.647 6.4 0 1.548-.368 2.9-1.839 2.9-.58 0-1.027-.23-1.664-1.004-.496-.601-1.343-1.878-2.832-4.358l-.617-1.028a44.908 44.908 0 0 0-1.255-1.98c.07-.109.141-.224.211-.327 1.12-1.667 2.118-2.602 3.358-2.602zm-10.201.553c1.265 0 2.058.791 2.675 1.446.307.327.737.871 1.234 1.579l-1.02 1.566c-.757 1.163-1.882 3.017-2.837 4.338-1.191 1.649-1.81 1.817-2.486 1.817-.524 0-1.038-.237-1.383-.794-.263-.426-.464-1.13-.464-2.046 0-2.221.63-4.535 1.66-6.088.454-.687.964-1.226 1.533-1.533a2.264 2.264 0 0 1 1.088-.285z"
        case .mistral: return "M17.143 3.429v3.428h-3.429v3.429h-3.428V6.857H6.857V3.43H3.43v13.714H0v3.428h10.286v-3.428H6.857v-3.429h3.429v3.429h3.429v-3.429h3.428v3.429h-3.428v3.428H24v-3.428h-3.43V3.429z"
        case .deepseek: return "M23.748 4.651c-.254-.124-.364.113-.512.233-.051.04-.094.09-.137.137-.372.397-.806.657-1.373.626-.829-.046-1.537.214-2.163.848-.133-.782-.575-1.248-1.247-1.548-.352-.155-.708-.311-.955-.65-.172-.24-.219-.509-.305-.774-.055-.16-.11-.323-.293-.35-.2-.031-.278.136-.356.276-.313.572-.434 1.202-.422 1.84.027 1.436.633 2.58 1.838 3.393.137.094.172.187.129.323-.082.28-.18.553-.266.833-.055.179-.137.218-.328.14a5.5 5.5 0 0 1-1.737-1.179c-.857-.828-1.631-1.743-2.597-2.46a12 12 0 0 0-.689-.47c-.985-.957.13-1.743.387-1.836.27-.098.094-.433-.778-.428-.872.003-1.67.295-2.687.685a3 3 0 0 1-.465.136 9.6 9.6 0 0 0-2.883-.101c-1.885.21-3.39 1.1-4.497 2.622C.082 8.776-.231 10.854.152 13.02c.403 2.284 1.568 4.175 3.36 5.653 1.857 1.533 3.997 2.284 6.438 2.14 1.482-.085 3.132-.284 4.994-1.86.47.234.962.328 1.78.398.629.058 1.235-.031 1.705-.129.735-.155.684-.836.418-.961-2.155-1.004-1.682-.595-2.112-.926 1.095-1.295 2.768-3.598 3.284-6.733.05-.346.115-.834.108-1.114-.004-.171.035-.238.23-.257a4.2 4.2 0 0 0 1.545-.475c1.397-.763 1.96-2.016 2.093-3.517.02-.23-.004-.467-.247-.588M11.58 18.168c-2.088-1.642-3.101-2.183-3.52-2.16-.39.024-.32.472-.234.763.09.288.207.487.371.74.114.167.192.416-.113.603-.673.416-1.842-.14-1.897-.168-1.361-.801-2.5-1.86-3.301-3.306-.775-1.393-1.225-2.888-1.299-4.482-.02-.385.094-.522.477-.592a4.7 4.7 0 0 1 1.53-.038c2.131.311 3.946 1.264 5.467 2.774.868.86 1.525 1.887 2.202 2.89.72 1.066 1.494 2.082 2.48 2.915.348.291.626.513.892.677-.802.09-2.14.109-3.055-.615zm1.001-6.44a.306.306 0 0 1 .415-.287.3.3 0 0 1 .113.074.3.3 0 0 1 .086.214c0 .17-.136.307-.308.307a.303.303 0 0 1-.306-.307m3.11 1.596c-.2.081-.4.151-.591.16a1.25 1.25 0 0 1-.798-.254c-.274-.23-.47-.358-.551-.758a1.7 1.7 0 0 1 .015-.588c.07-.327-.007-.537-.238-.727-.188-.156-.426-.199-.689-.199a.6.6 0 0 1-.254-.078.253.253 0 0 1-.114-.358 1 1 0 0 1 .192-.21c.356-.202.767-.136 1.146.016.352.144.618.408 1.001.782.392.451.462.576.685.915.176.264.336.536.446.848.066.194-.02.353-.25.45"
        case .gemma: return "M11.04 19.32Q12 21.51 12 24q0-2.49.93-4.68.96-2.19 2.58-3.81t3.81-2.55Q21.51 12 24 12q-2.49 0-4.68-.93a12.3 12.3 0 0 1-3.81-2.58 12.3 12.3 0 0 1-2.58-3.81Q12 2.49 12 0q0 2.49-.96 4.68-.93 2.19-2.55 3.81a12.3 12.3 0 0 1-3.81 2.58Q2.49 12 0 12q2.49 0 4.68.96 2.19.93 3.81 2.55t2.55 3.81"
        case .huggingface: return "M12.025 1.13c-5.77 0-10.449 4.647-10.449 10.378 0 1.112.178 2.181.503 3.185.064-.222.203-.444.416-.577a.96.96 0 0 1 .524-.15c.293 0 .584.124.84.284.278.173.48.408.71.694.226.282.458.611.684.951v-.014c.017-.324.106-.622.264-.874s.403-.487.762-.543c.3-.047.596.06.787.203s.31.313.4.467c.15.257.212.468.233.542.01.026.653 1.552 1.657 2.54.616.605 1.01 1.223 1.082 1.912.055.537-.096 1.059-.38 1.572.637.121 1.294.187 1.967.187.657 0 1.298-.063 1.921-.178-.287-.517-.44-1.041-.384-1.581.07-.69.465-1.307 1.081-1.913 1.004-.987 1.647-2.513 1.657-2.539.021-.074.083-.285.233-.542.09-.154.208-.323.4-.467a1.08 1.08 0 0 1 .787-.203c.359.056.604.29.762.543s.247.55.265.874v.015c.225-.34.457-.67.683-.952.23-.286.432-.52.71-.694.257-.16.547-.284.84-.285a.97.97 0 0 1 .524.151c.228.143.373.388.43.625l.006.04a10.3 10.3 0 0 0 .534-3.273c0-5.731-4.678-10.378-10.449-10.378M8.327 6.583a1.5 1.5 0 0 1 .713.174 1.487 1.487 0 0 1 .617 2.013c-.183.343-.762-.214-1.102-.094-.38.134-.532.914-.917.71a1.487 1.487 0 0 1 .69-2.803m7.486 0a1.487 1.487 0 0 1 .689 2.803c-.385.204-.536-.576-.916-.71-.34-.12-.92.437-1.103.094a1.487 1.487 0 0 1 .617-2.013 1.5 1.5 0 0 1 .713-.174m-10.68 1.55a.96.96 0 1 1 0 1.921.96.96 0 0 1 0-1.92m13.838 0a.96.96 0 1 1 0 1.92.96.96 0 0 1 0-1.92M8.489 11.458c.588.01 1.965 1.157 3.572 1.164 1.607-.007 2.984-1.155 3.572-1.164.196-.003.305.12.305.454 0 .886-.424 2.328-1.563 3.202-.22-.756-1.396-1.366-1.63-1.32q-.011.001-.02.006l-.044.026-.01.008-.03.024q-.018.017-.035.036l-.032.04a1 1 0 0 0-.058.09l-.014.025q-.049.088-.11.19a1 1 0 0 1-.083.116 1.2 1.2 0 0 1-.173.18q-.035.029-.075.058a1.3 1.3 0 0 1-.251-.243 1 1 0 0 1-.076-.107c-.124-.193-.177-.363-.337-.444-.034-.016-.104-.008-.2.022q-.094.03-.216.087-.06.028-.125.063l-.13.074q-.067.04-.136.086a3 3 0 0 0-.135.096 3 3 0 0 0-.26.219 2 2 0 0 0-.12.121 2 2 0 0 0-.106.128l-.002.002a2 2 0 0 0-.09.132l-.001.001a1.2 1.2 0 0 0-.105.212q-.013.036-.024.073c-1.139-.875-1.563-2.317-1.563-3.203 0-.334.109-.457.305-.454m.836 10.354c.824-1.19.766-2.082-.365-3.194-1.13-1.112-1.789-2.738-1.789-2.738s-.246-.945-.806-.858-.97 1.499.202 2.362c1.173.864-.233 1.45-.685.64-.45-.812-1.683-2.896-2.322-3.295s-1.089-.175-.938.647 2.822 2.813 2.562 3.244-1.176-.506-1.176-.506-2.866-2.567-3.49-1.898.473 1.23 2.037 2.16c1.564.932 1.686 1.178 1.464 1.53s-3.675-2.511-4-1.297c-.323 1.214 3.524 1.567 3.287 2.405-.238.839-2.71-1.587-3.216-.642-.506.946 3.49 2.056 3.522 2.064 1.29.33 4.568 1.028 5.713-.624m5.349 0c-.824-1.19-.766-2.082.365-3.194 1.13-1.112 1.789-2.738 1.789-2.738s.246-.945.806-.858.97 1.499-.202 2.362c-1.173.864.233 1.45.685.64.451-.812 1.683-2.896 2.322-3.295s1.089-.175.938.647-2.822 2.813-2.562 3.244 1.176-.506 1.176-.506 2.866-2.567 3.49-1.898-.473 1.23-2.037 2.16c-1.564.932-1.686 1.178-1.464 1.53s3.675-2.511 4-1.297c.323 1.214-3.524 1.567-3.287 2.405.238.839 2.71-1.587 3.216-.642.506.946-3.49 2.056-3.522 2.064-1.29.33-4.568 1.028-5.713-.624"
        case .ollama: return "M16.361 10.26a.894.894 0 0 0-.558.47l-.072.148.001.207c0 .193.004.217.059.353.076.193.152.312.291.448.24.238.51.3.872.205a.86.86 0 0 0 .517-.436.752.752 0 0 0 .08-.498c-.064-.453-.33-.782-.724-.897a1.06 1.06 0 0 0-.466 0zm-9.203.005c-.305.096-.533.32-.65.639a1.187 1.187 0 0 0-.06.52c.057.309.31.59.598.667.362.095.632.033.872-.205.14-.136.215-.255.291-.448.055-.136.059-.16.059-.353l.001-.207-.072-.148a.894.894 0 0 0-.565-.472 1.02 1.02 0 0 0-.474.007Zm4.184 2c-.131.071-.223.25-.195.383.031.143.157.288.353.407.105.063.112.072.117.136.004.038-.01.146-.029.243-.02.094-.036.194-.036.222.002.074.07.195.143.253.064.052.076.054.255.059.164.005.198.001.264-.03.169-.082.212-.234.15-.525-.052-.243-.042-.28.087-.355.137-.08.281-.219.324-.314a.365.365 0 0 0-.175-.48.394.394 0 0 0-.181-.033c-.126 0-.207.03-.355.124l-.085.053-.053-.032c-.219-.13-.259-.145-.391-.143a.396.396 0 0 0-.193.032zm.39-2.195c-.373.036-.475.05-.654.086-.291.06-.68.195-.951.328-.94.46-1.589 1.226-1.787 2.114-.04.176-.045.234-.045.53 0 .294.005.357.043.524.264 1.16 1.332 2.017 2.714 2.173.3.033 1.596.033 1.896 0 1.11-.125 2.064-.727 2.493-1.571.114-.226.169-.372.22-.602.039-.167.044-.23.044-.523 0-.297-.005-.355-.045-.531-.288-1.29-1.539-2.304-3.072-2.497a6.873 6.873 0 0 0-.855-.031zm.645.937a3.283 3.283 0 0 1 1.44.514c.223.148.537.458.671.662.166.251.26.508.303.82.02.143.01.251-.043.482-.08.345-.332.705-.672.957a3.115 3.115 0 0 1-.689.348c-.382.122-.632.144-1.525.138-.582-.006-.686-.01-.853-.042-.57-.107-1.022-.334-1.35-.68-.264-.28-.385-.535-.45-.946-.03-.192.025-.509.137-.776.136-.326.488-.73.836-.963.403-.269.934-.46 1.422-.512.187-.02.586-.02.773-.002zm-5.503-11a1.653 1.653 0 0 0-.683.298C5.617.74 5.173 1.666 4.985 2.819c-.07.436-.119 1.04-.119 1.503 0 .544.064 1.24.155 1.721.02.107.031.202.023.208a8.12 8.12 0 0 1-.187.152 5.324 5.324 0 0 0-.949 1.02 5.49 5.49 0 0 0-.94 2.339 6.625 6.625 0 0 0-.023 1.357c.091.78.325 1.438.727 2.04l.13.195-.037.064c-.269.452-.498 1.105-.605 1.732-.084.496-.095.629-.095 1.294 0 .67.009.803.088 1.266.095.555.288 1.143.503 1.534.071.128.243.393.264.407.007.003-.014.067-.046.141a7.405 7.405 0 0 0-.548 1.873c-.062.417-.071.552-.071.991 0 .56.031.832.148 1.279L3.42 24h1.478l-.05-.091c-.297-.552-.325-1.575-.068-2.597.117-.472.25-.819.498-1.296l.148-.29v-.177c0-.165-.003-.184-.057-.293a.915.915 0 0 0-.194-.25 1.74 1.74 0 0 1-.385-.543c-.424-.92-.506-2.286-.208-3.451.124-.486.329-.918.544-1.154a.787.787 0 0 0 .223-.531c0-.195-.07-.355-.224-.522a3.136 3.136 0 0 1-.817-1.729c-.14-.96.114-2.005.69-2.834.563-.814 1.353-1.336 2.237-1.475.199-.033.57-.028.776.01.226.04.367.028.512-.041.179-.085.268-.19.374-.431.093-.215.165-.333.36-.576.234-.29.46-.489.822-.729.413-.27.884-.467 1.352-.561.17-.035.25-.04.569-.04.319 0 .398.005.569.04a4.07 4.07 0 0 1 1.914.997c.117.109.398.457.488.602.034.057.095.177.132.267.105.241.195.346.374.43.14.068.286.082.503.045.343-.058.607-.053.943.016 1.144.23 2.14 1.173 2.581 2.437.385 1.108.276 2.267-.296 3.153-.097.15-.193.27-.333.419-.301.322-.301.722-.001 1.053.493.539.801 1.866.708 3.036-.062.772-.26 1.463-.533 1.854a2.096 2.096 0 0 1-.224.258.916.916 0 0 0-.194.25c-.054.109-.057.128-.057.293v.178l.148.29c.248.476.38.823.498 1.295.253 1.008.231 2.01-.059 2.581a.845.845 0 0 0-.044.098c0 .006.329.009.732.009h.73l.02-.074.036-.134c.019-.076.057-.3.088-.516.029-.217.029-1.016 0-1.258-.11-.875-.295-1.57-.597-2.226-.032-.074-.053-.138-.046-.141.008-.005.057-.074.108-.152.376-.569.607-1.284.724-2.228.031-.26.031-1.378 0-1.628-.083-.645-.182-1.082-.348-1.525a6.083 6.083 0 0 0-.329-.7l-.038-.064.131-.194c.402-.604.636-1.262.727-2.04a6.625 6.625 0 0 0-.024-1.358 5.512 5.512 0 0 0-.939-2.339 5.325 5.325 0 0 0-.95-1.02 8.097 8.097 0 0 1-.186-.152.692.692 0 0 1 .023-.208c.208-1.087.201-2.443-.017-3.503-.19-.924-.535-1.658-.98-2.082-.354-.338-.716-.482-1.15-.455-.996.059-1.8 1.205-2.116 3.01a6.805 6.805 0 0 0-.097.726c0 .036-.007.066-.015.066a.96.96 0 0 1-.149-.078A4.857 4.857 0 0 0 12 3.03c-.832 0-1.687.243-2.456.698a.958.958 0 0 1-.148.078c-.008 0-.015-.03-.015-.066a6.71 6.71 0 0 0-.097-.725C8.997 1.392 8.337.319 7.46.048a2.096 2.096 0 0 0-.585-.041Zm.293 1.402c.248.197.523.759.682 1.388.03.113.06.244.069.292.007.047.026.152.041.233.067.365.098.76.102 1.24l.002.475-.12.175-.118.178h-.278c-.324 0-.646.041-.954.124l-.238.06c-.033.007-.038-.003-.057-.144a8.438 8.438 0 0 1 .016-2.323c.124-.788.413-1.501.696-1.711.067-.05.079-.049.157.013zm9.825-.012c.17.126.358.46.498.888.28.854.36 2.028.212 3.145-.019.14-.024.151-.057.144l-.238-.06a3.693 3.693 0 0 0-.954-.124h-.278l-.119-.178-.119-.175.002-.474c.004-.669.066-1.19.214-1.772.157-.623.434-1.185.68-1.382.078-.062.09-.063.159-.012z"
        case .anthropic: return "M17.3041 3.541h-3.6718l6.696 16.918H24Zm-10.6082 0L0 20.459h3.7442l1.3693-3.5527h7.0052l1.3693 3.5528h3.7442L10.5363 3.5409Zm-.3712 10.2232 2.2914-5.9456 2.2914 5.9456Z"
        case .xai: return "M14.234 10.162 22.977 0h-2.072l-7.591 8.824L7.251 0H.258l9.168 13.343L.258 24H2.33l8.016-9.318L16.749 24h6.993zm-2.837 3.299-.929-1.329L3.076 1.56h3.182l5.965 8.532.929 1.329 7.754 11.09h-3.182z"
        case .openrouter: return "M16.778 1.844v1.919q-.569-.026-1.138-.032-.708-.008-1.415.037c-1.93.126-4.023.728-6.149 2.237-2.911 2.066-2.731 1.95-4.14 2.75-.396.223-1.342.574-2.185.798-.841.225-1.753.333-1.751.333v4.229s.768.108 1.61.333c.842.224 1.789.575 2.185.799 1.41.798 1.228.683 4.14 2.75 2.126 1.509 4.22 2.11 6.148 2.236.88.058 1.716.041 2.555.005v1.918l7.222-4.168-7.222-4.17v2.176c-.86.038-1.611.065-2.278.021-1.364-.09-2.417-.357-3.979-1.465-2.244-1.593-2.866-2.027-3.68-2.508.889-.518 1.449-.906 3.822-2.59 1.56-1.109 2.614-1.377 3.978-1.466.667-.044 1.418-.017 2.278.02v2.176L24 6.014Z"
        // Z.ai — the international brand of Zhipu AI, publisher of the GLM family.
        case .zhipu: return "M12.105 2L9.927 4.953H.653L2.83 2h9.276zM23.254 19.048L21.078 22h-9.242l2.174-2.952h9.244zM24 2L9.264 22H0L14.736 2H24z"
        // Microsoft four-square silhouette, for the Phi family (Microsoft Research).
        case .microsoft: return "M11.4 24H0V12.6h11.4V24zM24 24H12.6V12.6H24V24zM11.4 11.4H0V0h11.4v11.4zm12.6 0H12.6V0H24v11.4z"
        case .none: return nil
        }
    }

    /// Official brand colour; black marks use .primary so they survive dark mode.
    var brandColor: Color {
        switch self {
        case .qwen: return Color(hex: "615CED")
        case .meta: return Color(hex: "0467DF")
        case .mistral: return Color(hex: "FA520F")
        case .deepseek: return Color(hex: "4D6BFE")
        case .gemma: return Color(hex: "8E75B2")
        case .huggingface: return Color(hex: "FFD21E")
        case .ollama: return .primary
        case .anthropic: return Color(hex: "D97757")
        case .xai: return .primary
        case .openrouter: return Color(hex: "6467F2")
        case .zhipu: return Color(hex: "2E8BF0")
        case .microsoft: return .primary
        case .none: return .secondary
        }
    }

    /// Model id is checked before provider so DeepSeek-R1-Distill-Qwen resolves
    /// to DeepSeek rather than Qwen.
    static func detect(providerId: String, modelId: String) -> ModelBrand {
        let m = modelId.lowercased()
        if m.contains("deepseek") { return .deepseek }
        if m.contains("qwen")     { return .qwen }
        if m.contains("llama")    { return .meta }
        if m.contains("mistral") || m.contains("mixtral") { return .mistral }
        if m.contains("gemma") || m.contains("gemini") { return .gemma }
        if m.contains("glm")      { return .zhipu }
        if m.contains("phi-3") || m.contains("phi-4") || m.contains("phi3") || m.contains("phi4") { return .microsoft }
        if m.contains("smollm")   { return .huggingface }
        switch providerId.lowercased() {
        case "ollama":     return .ollama
        case "anthropic":  return .anthropic
        case "xai":        return .xai
        case "openrouter": return .openrouter
        case "qwen":       return .qwen
        case "mlx":        return .huggingface
        default:           return .none
        }
    }
}

// MARK: - Spec-correct SVG tokenizer
//
// ClaudeLogo's parser assumes space-separated numbers. Real brand marks are
// MINIFIED: ".5.5" is two numbers (a second '.' starts a new one) and arc flags
// are single characters that run together ("01.5" == flag 0, flag 1, then .5).
// Greedy parsing yields Double(".5.5") == nil, which aborts the whole path —
// which is why the marks rendered empty. This tokenizer follows the SVG grammar.

struct BrandCmd { let op: Character; let args: [CGFloat] }

func brandArgsNeeded(_ op: Character) -> Int {
    switch Character(op.uppercased()) {
    case "M", "L", "T": return 2
    case "H", "V": return 1
    case "C": return 6
    case "S", "Q": return 4
    case "A": return 7
    case "Z": return 0
    default: return 0
    }
}

func parseBrandPath(_ d: String) -> [BrandCmd] {
    var out: [BrandCmd] = []
    let s = Array(d)
    var i = 0
    var op: Character = "M"

    func skipSep() {
        while i < s.count, s[i] == " " || s[i] == "," || s[i] == "\n"
            || s[i] == "\t" || s[i] == "\r" { i += 1 }
    }
    func readNumber() -> CGFloat? {
        skipSep()
        guard i < s.count else { return nil }
        let start = i
        if s[i] == "+" || s[i] == "-" { i += 1 }
        var sawDot = false, sawDigit = false
        loop: while i < s.count {
            let c = s[i]
            if c.isNumber { sawDigit = true; i += 1 }
            else if c == "." {
                if sawDot { break loop }   // second dot begins the NEXT number
                sawDot = true; i += 1
            } else if (c == "e" || c == "E"), sawDigit, i + 1 < s.count,
                      s[i+1].isNumber || s[i+1] == "-" || s[i+1] == "+" {
                i += 2
                while i < s.count, s[i].isNumber { i += 1 }
                break loop
            } else { break loop }
        }
        guard sawDigit else { i = start; return nil }
        return CGFloat(Double(String(s[start..<i])) ?? 0)
    }
    // Arc large-arc/sweep flags are exactly one character and may be glued to
    // the following number.
    func readFlag() -> CGFloat? {
        skipSep()
        guard i < s.count, s[i] == "0" || s[i] == "1" else { return readNumber() }
        let v: CGFloat = s[i] == "1" ? 1 : 0
        i += 1
        return v
    }

    while i < s.count {
        skipSep()
        guard i < s.count else { break }
        if s[i].isLetter {
            op = s[i]; i += 1
            if op == "Z" || op == "z" { out.append(BrandCmd(op: op, args: [])); continue }
        }
        let need = brandArgsNeeded(op)
        if need == 0 { i += 1; continue }
        var args: [CGFloat] = []
        var ok = true
        for k in 0..<need {
            let v = ((op == "A" || op == "a") && (k == 3 || k == 4)) ? readFlag() : readNumber()
            guard let vv = v else { ok = false; break }
            args.append(vv)
        }
        if !ok { break }
        out.append(BrandCmd(op: op, args: args))
        if op == "M" { op = "L" } else if op == "m" { op = "l" }  // implicit lineto
    }
    return out
}

// MARK: - Renderer (cubic + quadratic + elliptical arcs), auto-fit to the frame

struct BrandMarkPath: Shape {
    let d: String

    func path(in rect: CGRect) -> Path {
        let raw = build()
        let b = raw.boundingRect
        guard b.width > 0, b.height > 0, b.width.isFinite, b.height.isFinite else { return raw }
        // Fit + centre by the real bounding box, so the mark is always visible
        // regardless of the source viewBox.
        let s = min(rect.width / b.width, rect.height / b.height)
        let tx = rect.midX - b.midX * s
        let ty = rect.midY - b.midY * s
        return raw.applying(CGAffineTransform(a: s, b: 0, c: 0, d: s, tx: tx, ty: ty))
    }

    func build() -> Path {
        var p = Path()
        var cur = CGPoint.zero, sub = CGPoint.zero
        var lastCubic: CGPoint? = nil
        var lastQuad: CGPoint? = nil

        for cmd in parseBrandPath(d) {
            let a = cmd.args
            let rel = cmd.op.isLowercase
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                rel ? CGPoint(x: cur.x + x, y: cur.y + y) : CGPoint(x: x, y: y)
            }
            switch Character(cmd.op.uppercased()) {
            case "M":
                let q = pt(a[0], a[1]); p.move(to: q); cur = q; sub = q
                lastCubic = nil; lastQuad = nil
            case "L":
                let q = pt(a[0], a[1]); p.addLine(to: q); cur = q
                lastCubic = nil; lastQuad = nil
            case "H":
                let q = CGPoint(x: rel ? cur.x + a[0] : a[0], y: cur.y)
                p.addLine(to: q); cur = q; lastCubic = nil; lastQuad = nil
            case "V":
                let q = CGPoint(x: cur.x, y: rel ? cur.y + a[0] : a[0])
                p.addLine(to: q); cur = q; lastCubic = nil; lastQuad = nil
            case "C":
                let c1 = pt(a[0], a[1]), c2 = pt(a[2], a[3]), e = pt(a[4], a[5])
                p.addCurve(to: e, control1: c1, control2: c2)
                cur = e; lastCubic = c2; lastQuad = nil
            case "S":
                let c1 = lastCubic.map { CGPoint(x: 2*cur.x - $0.x, y: 2*cur.y - $0.y) } ?? cur
                let c2 = pt(a[0], a[1]), e = pt(a[2], a[3])
                p.addCurve(to: e, control1: c1, control2: c2)
                cur = e; lastCubic = c2; lastQuad = nil
            case "Q":
                let c = pt(a[0], a[1]), e = pt(a[2], a[3])
                p.addQuadCurve(to: e, control: c); cur = e; lastQuad = c; lastCubic = nil
            case "T":
                let c = lastQuad.map { CGPoint(x: 2*cur.x - $0.x, y: 2*cur.y - $0.y) } ?? cur
                let e = pt(a[0], a[1])
                p.addQuadCurve(to: e, control: c); cur = e; lastQuad = c; lastCubic = nil
            case "A":
                let e = pt(a[5], a[6])
                arc(&p, from: cur, to: e, rx: a[0], ry: a[1], rot: a[2],
                    large: a[3] != 0, sweep: a[4] != 0)
                cur = e; lastCubic = nil; lastQuad = nil
            case "Z":
                p.closeSubpath(); cur = sub; lastCubic = nil; lastQuad = nil
            default: break
            }
        }
        return p
    }

    /// Endpoint-parameterised elliptical arc → cubics (W3C F.6.5), so the arc
    /// stays in the same subpath and fills correctly.
    private func arc(_ p: inout Path, from p1: CGPoint, to p2: CGPoint,
                     rx: CGFloat, ry: CGFloat, rot: CGFloat, large: Bool, sweep: Bool) {
        if rx == 0 || ry == 0 || (p1.x == p2.x && p1.y == p2.y) { p.addLine(to: p2); return }
        var rx = abs(rx), ry = abs(ry)
        let phi = rot * .pi / 180, cosP = cos(phi), sinP = sin(phi)
        let dx = (p1.x - p2.x)/2, dy = (p1.y - p2.y)/2
        let x1 =  cosP*dx + sinP*dy, y1 = -sinP*dx + cosP*dy
        let lam = (x1*x1)/(rx*rx) + (y1*y1)/(ry*ry)
        if lam > 1 { let k = sqrt(lam); rx *= k; ry *= k }
        let sign: CGFloat = (large != sweep) ? 1 : -1
        let num = max(0, rx*rx*ry*ry - rx*rx*y1*y1 - ry*ry*x1*x1)
        let den = rx*rx*y1*y1 + ry*ry*x1*x1
        let co = den == 0 ? 0 : sign * sqrt(num/den)
        let cxp = co * rx * y1 / ry, cyp = -co * ry * x1 / rx
        let cx = cosP*cxp - sinP*cyp + (p1.x+p2.x)/2
        let cy = sinP*cxp + cosP*cyp + (p1.y+p2.y)/2
        func ang(_ ux: CGFloat,_ uy: CGFloat,_ vx: CGFloat,_ vy: CGFloat) -> CGFloat {
            let dd = sqrt((ux*ux+uy*uy)*(vx*vx+vy*vy)); if dd == 0 { return 0 }
            var c = (ux*vx+uy*vy)/dd; c = min(1, max(-1, c))
            return ((ux*vy - uy*vx) < 0 ? -1 : 1) * acos(c)
        }
        let ux = (x1-cxp)/rx, uy = (y1-cyp)/ry, vx = (-x1-cxp)/rx, vy = (-y1-cyp)/ry
        let th1 = ang(1,0,ux,uy)
        var dth = ang(ux,uy,vx,vy)
        if !sweep && dth > 0 { dth -= 2 * .pi }
        if sweep && dth < 0 { dth += 2 * .pi }
        let segs = max(1, Int(ceil(abs(dth) / (.pi/2))))
        let delta = dth / CGFloat(segs)
        let t = 4.0/3.0 * tan(delta/4)
        var th = th1
        func pos(_ x: CGFloat) -> CGPoint {
            CGPoint(x: cx + rx*cos(x)*cosP - ry*sin(x)*sinP,
                    y: cy + rx*cos(x)*sinP + ry*sin(x)*cosP)
        }
        func der(_ x: CGFloat) -> CGPoint {
            CGPoint(x: -rx*sin(x)*cosP - ry*cos(x)*sinP,
                    y: -rx*sin(x)*sinP + ry*cos(x)*cosP)
        }
        for _ in 0..<segs {
            let e = th + delta
            let pA = pos(th), pB = pos(e), dA = der(th), dB = der(e)
            p.addCurve(to: pB,
                       control1: CGPoint(x: pA.x + t*dA.x, y: pA.y + t*dA.y),
                       control2: CGPoint(x: pB.x - t*dB.x, y: pB.y - t*dB.y))
            th = e
        }
    }
}

// MARK: - Views

struct ModelBrandLogo: View {
    let providerId: String
    let modelId: String
    var fallbackSymbol: String = "person.crop.circle"
    var accent: Color = .secondary
    var size: CGFloat = 16
    var useBrandColor: Bool = true

    private var brand: ModelBrand { .detect(providerId: providerId, modelId: modelId) }

    var body: some View {
        if let d = brand.pathD {
            BrandMarkPath(d: d)
                .fill(useBrandColor ? brand.brandColor : accent)
                .frame(width: size, height: size)
        } else {
            Image(systemName: fallbackSymbol)
                .font(.system(size: size * 0.82, weight: .semibold))
                .foregroundColor(accent)
                .frame(width: size, height: size)
        }
    }
}

extension ModelBrandLogo {
    init(model: GuestModel, size: CGFloat = 16, useBrandColor: Bool = true) {
        self.init(providerId: model.providerId, modelId: model.id,
                  fallbackSymbol: model.avatarSymbol, accent: model.accent,
                  size: size, useBrandColor: useBrandColor)
    }
}

/// AppKit menus can't host SwiftUI shapes, so menu rows use a rasterised copy.
@MainActor
enum BrandIcon {
    private static var cache: [String: NSImage] = [:]
    static func nsImage(providerId: String, modelId: String, size: CGFloat = 12) -> NSImage? {
        let brand = ModelBrand.detect(providerId: providerId, modelId: modelId)
        guard let d = brand.pathD else { return nil }
        let key = "\(brand)-\(Int(size))"
        if let c = cache[key] { return c }
        let renderer = ImageRenderer(content:
            BrandMarkPath(d: d).fill(brand.brandColor).frame(width: size, height: size))
        renderer.scale = 3
        guard let img = renderer.nsImage else { return nil }
        cache[key] = img
        return img
    }
}
