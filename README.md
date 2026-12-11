「裁缝铺」输入方案，把不同来源“剪裁、拼接、定制”成一套适合自己的方案。

## 虎整句

从官方整句衍生，增加了拼音反查。虎整句和拼音整句共用 TCSKNM03 五阶模型。新安装时，从下方模型发布页下载 `sentence-fivegram-mobile.bin`，放到 Rime 用户目录下的 `models/` 文件夹，再重新载入输入法。
- 官方整句：[github](https://github.com/lvyww/tiger-sentense-rime)
- 模型链接：
  + [modelscope](https://modelscope.cn/models/luozikuan/sentence-fivegram/file/view/master/sentence-fivegram-mobile.bin)
  + [github](https://github.com/luozikuan/rime-tailor/releases/tag/model)

1. 连续输入每个单字的编码，中间不按空格
1. 一简字至少输入两码：“我”输入 `tu`
1. 前 1500 字使用最优码：最短且不选重
1. “的”字由 `un` 特设为 `ue`
1. 非首选字词组句时，必须嵌入选重键或数字： `hh2ah` $\rightarrow$ 慢慢来，`b;ot` $\rightarrow$ 如果是
1. 整句候选请用 Tab 或方向键切换，不能用数字键直接选择
1. 中文标点模式下，句首按 `;` 打开快符菜单。按空格或 `1` 上屏 `：`，再按 `;` 或按 `2` 上屏 `；`，按 `a`–`z` 直接上屏对应的快符，例如 `;a` 上屏 `！`。
1. 以下单字编码有变，建议集中练习：敌强层吐档羊首络仅汽施启存题者耆簇办谦近集匕审种轼射烁
1. 补充语料文件为 `sentence.supplement.txt`，与拼音整句共用。
1. 句首和句中都可以在单个拼音音节前加反引号，后面直接接虎码。例如 <code>`nibh</code> 分为 <code>`ni bh</code>，首选「你好」。连续两个拼音音节各加一个反引号，例如 <code>tu`ji`yujxuegm</code> 输入「我觊觎你的美」；按示例将第二个音节写成 <code>`ju</code> 也能得到同一句。混输时一简仍需至少两码。音节末可用 `7`、`8`、`9`、`0` 指定一至四声。

## 拼音
全拼、小鹤双拼、九键、西戈码和乱序 17 键都可以单独使用拼音词库。载入方案时，如果用户目录和共享目录下的 `models/sentence-fivegram-mobile.bin` 都不存在或无法加载，拼音会自动使用词库候选。装好模型并重新载入输入法后，拼音会恢复模型整句候选。虎整句仍然需要模型。

和地球拼音一样使用 CC-CEDICT 词库整理成简体字的带声调版本，可使用声调来降低重码率，使用了万象方案中的词频。
- 地球拼音链接：https://github.com/rime/rime-terra-pinyin
- CC-CEDICT 词库链接：https://www.mdbg.net/chinese/dictionary?page=cedict
- 万象方案链接：https://github.com/amzxyz/rime_wanxiang

1. 声调使用 7890 输入，声调连续输入时以最后输入的声调为准。
1. 使用 ' 键分词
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
2. 可切换为万象英文词库，开启方式为将万象词库的 dicts 文件夹放到方案目录下，然后在 easy_en.schema.yaml 中设置 `translator/dictionary: wanxiang_english`
