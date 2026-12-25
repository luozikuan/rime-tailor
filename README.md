「裁缝铺」输入方案，把不同来源“剪裁、拼接、定制”成一套适合自己的方案。

## 虎整句

从官方整句衍生，增加了拼音反查。虎整句和拼音整句共用 TCSKNM03 v3 字音联合五阶模型。从 Release 模型发布页下载 `Models/joint-fivegram.bin` 放到 Rime 用户目录下的 `models/`。
- 官方整句：[github](https://github.com/lvyww/tiger-sentense-rime)

1. 连续输入每个单字的编码，中间不按空格
1. 一简字至少输入两码：“我”输入 `tu`
1. 前 1500 字使用最优码：最短且不选重
1. 字集默认设为「常用」。切换到「全集」后会同时检索 `tiger_sentence_extended.dict.yaml` 中的生僻字。按 Ctrl+Shift+J 切换。
1. “的”字由 `un` 特设为 `ue`
1. 非首选字词组句时，必须嵌入选重键或数字： `hh2ah` $\rightarrow$ 慢慢来，`b;ot` $\rightarrow$ 如果是
1. 整句候选请用 Tab 或方向键切换，不能用数字键直接选择
1. 中文标点模式下，句首按 `;` 打开快符菜单。按空格或 `1` 上屏 `：`，再按 `;` 或按 `2` 上屏 `；`，按 `a`–`z` 直接上屏对应的快符，例如 `;a` 上屏 `！`。
1. 以下单字编码有变，建议集中练习：敌强层吐档羊首络仅汽施启存题者耆簇办谦近集匕审种轼射烁
1. 补充语料文件为 `sentence.supplement.txt`，与拼音整句共用。
1. 句首和句中都可以在单个拼音音节前加反引号，后面直接接虎码。例如 <code>`nibh</code> 分为 <code>`ni bh</code>，首选「你好」。连续两个拼音音节各加一个反引号，例如 <code>tu`ji`yujxuegm</code> 输入「我觊觎你的美」。混输时一简仍需至少两码。音节末可用 `7`、`8`、`9`、`0` 指定一至四声。

虎码直接在 `tiger_sentence_base.dict.yaml` 和 `tiger_sentence_extended.dict.yaml` 中维护。每行用 Tab 分隔字词、1 至 4 位小写虎码及可选的组句最优码 `stem`。当前编码等于组句最优码时省略 `stem`。修改词典后重新部署 Rime。

## 拼音
全拼、小鹤双拼、九键、西戈码和乱序 17 键使用自带的 `pinyin.dict.yaml` 生成候选并匹配声调。字音联合模型按汉字及其无调拼音打分。如果用户目录和共享目录下的 `models/joint-fivegram.bin` 都不存在或无法加载，拼音会自动使用词库候选。

和地球拼音一样使用 CC-CEDICT 词库整理成简体字的带声调版本，可使用声调来降低重码率，使用了万象方案中的词频。
- 地球拼音链接：https://github.com/rime/rime-terra-pinyin
- CC-CEDICT 词库链接：https://www.mdbg.net/chinese/dictionary?page=cedict
- 万象方案链接：https://github.com/amzxyz/rime_wanxiang

1. 声调使用 7890 输入，声调连续输入时以最后输入的声调为准。
1. 使用 ' 键分词
1. 首选整句的归一化置信度达到 90% 时显示一条整句，否则最多三条，之后接词库候选。将 `pinyin_sentence/candidate_limit` 设为整数可指定固定上限。
1. 选中并提交非首选整句后，输入法会按无声调的拼音音节学习纠正片段。各拼音方案共用 Rime 用户目录中的 `pinyin-learning.txt`，切换方案后输入相同音节也会提高对应整句的排序。旧记录在拼写规则版本相符且能唯一还原音节时自动导入。可将 `pinyin_sentence/candidate_learning` 设为 `false` 关闭该方案的整句学习。

#### 小鹤双拼
在拼音方案的基础上使用小鹤双拼的拼写运算
- 小鹤双拼链接：https://flypy.cc/

#### t9（手机）
使用数字键输入拼音整句，例如 `64426` 输入「你好」。元书的九键键盘使用其内置的 `t9_processor`。

#### 西戈码（手机）
在拼音方案的基础上使用西戈码的拼写运算
- 西戈码链接：https://www.bilibili.com/video/BV1aipxzPEj5/?t=705.3

#### 乱序17键（手机）
在拼音方案的基础上使用乱序17键的拼写运算

## 英文
1. 使用 easy_en 的英文词库
