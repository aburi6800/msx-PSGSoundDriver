; ====================================================================================================
;
; PSG Sound Driver  Version 2.0.0
;
; licence:MIT Licence
; copyright-holders:Hitoshi Iwai(aburi6800)
;
; 互換性:
;   - 公開API (SOUNDDRV_INIT/EXEC/BGMPLAY/SFXPLAY/STOP/PAUSE/RESUME/STATE) と
;     BGM/SFXデータ形式は従来版と同一。
;   - ワークエリアの内部レイアウトは従来版と異なる。利用側がワークを直接
;     参照している場合は SOUNDDRV_ACTIVE_MASK を使うこと。
;       bit0-2: BGMトラック0-2 再生中
;       bit3-5: SFXトラック0-2 再生中
;   - 音長0は仕様外。従来版では約256フレーム持続したが、本版では255として扱う。
;
; 主な効率化:
;   - ウェイト確認をSOUNDDRV_EXECにインライン展開し、ウェイト=0を未登録/終了とする
;   - ACTIVE_MASK / SFX_MASK により、終了チェックとSFX再生中判定をAND一発にする
;   - ミキシングは変化時のみ再計算する (値はR7のビット位置にシフト済みで保持)
;   - シーケンスポインタをDEに保持し、コマンド判定を頻度順にする
;   - 優先度はトラックごとではなくBGM/SFXごとに1バイトで保持する
;   - PSGレジスタはBIOS (WRTPSG/GICINI) 経由ではなくI/Oポート ($A0/$A1) 直書き。
;     WRTPSGは内部でEIするため、割り込みハンドラ内やDI区間から呼ぶと
;     割り込みが再許可されてしまう (実BIOSではレジスタ選択とデータ書き込みの
;     間にもEIが入る)。本ドライバはPSGを占有する前提で、PLAY文のキュー初期化
;     (GICINIの副作用) は行わない。
;
; ====================================================================================================

SECTION code_user

PUBLIC SOUNDDRV_INIT
PUBLIC SOUNDDRV_EXEC
PUBLIC SOUNDDRV_BGMPLAY
PUBLIC SOUNDDRV_SFXPLAY
PUBLIC SOUNDDRV_STOP
PUBLIC SOUNDDRV_PAUSE
PUBLIC SOUNDDRV_RESUME
PUBLIC SOUNDDRV_STATE
PUBLIC SOUNDDRV_ACTIVE_MASK

; ====================================================================================================
; DRIVER INITIALIZE
; ====================================================================================================
SOUNDDRV_INIT:
    DI
    PUSH AF
    PUSH BC
    PUSH DE
    PUSH HL
    PUSH IX
    PUSH IY

    ; ■PSG初期化 (I/O直書き: R0-R13を0、R7のみ全OFF設定)
    LD B,14
    XOR A
SOUNDDRV_INIT_PSG:
    OUT ($A0),A                     ; レジスタ選択
    PUSH AF
    CP 7
    JR NZ,SOUNDDRV_INIT_PSG_ZERO
    LD A,%10111111                  ; R7: 全チャンネルOFF (bit7=1,bit6=0)
    JR SOUNDDRV_INIT_PSG_WRITE
SOUNDDRV_INIT_PSG_ZERO:
    XOR A
SOUNDDRV_INIT_PSG_WRITE:
    OUT ($A1),A                     ; データ書き込み
    POP AF
    INC A
    DJNZ SOUNDDRV_INIT_PSG

    ; ■H.TIMIバックアップ
    LD HL,$FD9F
    LD DE,SOUNDDRV_H_TIMI_BACKUP
    LD BC,5
    LDIR

    ; ■H.TIMI書き換え
    LD A,$C3                        ; JP
    LD HL,SOUNDDRV_EXEC
    LD ($FD9F+0),A
    LD ($FD9F+1),HL

    ; ■ステータス/マスク/優先度初期化
    XOR A
    LD (SOUNDDRV_STATE),A
    LD (SOUNDDRV_ACTIVE_MASK),A
    LD (SOUNDDRV_SFX_MASK),A
    LD (SOUNDDRV_MIX_DIRTY),A
    LD (SOUNDDRV_BGM_PRI),A
    LD (SOUNDDRV_SFX_PRI),A

    ; ■BGM/SFXワークエリア初期化 (6トラック分すべて)
    LD HL,SOUNDDRV_BGMWK
    LD B,SOUNDDRV_WORK_DATASIZE*6
SOUNDDRV_INIT_2:
    LD (HL),0
    INC HL
    DJNZ SOUNDDRV_INIT_2

    POP IY
    POP IX
    POP HL
    POP DE
    POP BC
    POP AF
    EI
    RET


; ====================================================================================================
; BGM PLAY
; IN  : HL = BGMデータの先頭アドレス (優先度1byte + トラックアドレス2byte x3)
; ====================================================================================================
SOUNDDRV_BGMPLAY:
    DI
    PUSH AF
    PUSH BC
    PUSH DE
    PUSH HL
    PUSH IX
    PUSH IY

    LD A,(HL)                       ; 優先度
    LD (SOUNDDRV_BGM_PRI),A
    INC HL
    LD IX,SOUNDDRV_BGMWK
    XOR A                           ; A=0: BGM
    CALL SOUNDDRV_INITWK

    LD A,1
    LD (SOUNDDRV_MIX_DIRTY),A
    LD A,(SOUNDDRV_STATE)
    OR SOUNDDRV_STATE_PLAY
    LD (SOUNDDRV_STATE),A

    POP IY
    POP IX
    POP HL
    POP DE
    POP BC
    POP AF
    EI
    RET


; ====================================================================================================
; SFX PLAY
; IN  : HL = SFXデータの先頭アドレス (優先度1byte + トラックアドレス2byte x3)
; ====================================================================================================
SOUNDDRV_SFXPLAY:
    DI
    PUSH AF
    PUSH BC
    PUSH DE
    PUSH HL
    PUSH IX
    PUSH IY

    ; ■プライオリティ判定 (従来版と同じくBGMとSFXの優先度のORと比較する)
    LD A,(SOUNDDRV_BGM_PRI)
    LD B,A
    LD A,(SOUNDDRV_SFX_PRI)
    OR B
    LD B,A
    LD A,(HL)                       ; SFXデータのプライオリティ
    CP B
    JR C,SOUNDDRV_SFXPLAY_EXIT      ; 優先度が低ければ再生しない

    LD (SOUNDDRV_SFX_PRI),A
    INC HL
    LD IX,SOUNDDRV_SFXWK
    LD A,$80                        ; A=$80: SFX (ワークのフラグbit7)
    CALL SOUNDDRV_INITWK

    LD A,1
    LD (SOUNDDRV_MIX_DIRTY),A
    LD A,(SOUNDDRV_STATE)
    OR SOUNDDRV_STATE_PLAY
    LD (SOUNDDRV_STATE),A

SOUNDDRV_SFXPLAY_EXIT:
    POP IY
    POP IX
    POP HL
    POP DE
    POP BC
    POP AF
    EI
    RET

; ----------------------------------------------------------------------------------------------------
; ワークエリア初期化処理 (再生開始時のみ呼ばれるので速度より分かりやすさ優先)
; IN  : HL = トラックアドレス3個の先頭
;       IX = 設定対象のトラックワーク先頭
;       A  = $00:BGM / $80:SFX
; ----------------------------------------------------------------------------------------------------
SOUNDDRV_INITWK:
    LD (SOUNDDRV_TMP_FLAG),A
    LD B,3                          ; チャンネル数
    LD C,%00000001                  ; チャンネルマスク

SOUNDDRV_INITWK_L1:
    ; ACTIVE_MASK上のビット位置を求める (BGM:bit0-2 / SFX:bit3-5)
    LD A,C
    LD E,A
    LD A,(SOUNDDRV_TMP_FLAG)
    OR A
    JR Z,SOUNDDRV_INITWK_BITDONE
    LD A,E
    ADD A,A
    ADD A,A
    ADD A,A
    LD E,A
SOUNDDRV_INITWK_BITDONE:
    LD A,E
    LD (SOUNDDRV_TMP_BIT),A

    ; トラックデータアドレス取得
    LD E,(HL)
    INC HL
    LD D,(HL)
    INC HL
    LD (IX+1),E                     ; 次に読むアドレス
    LD (IX+2),D
    LD (IX+3),E                     ; ループ先頭アドレス
    LD (IX+4),D
    LD (IX+5),0                     ; デチューン

    LD A,D
    OR E
    JR Z,SOUNDDRV_INITWK_INACTIVE

    ; アドレスあり: 最初のフレームで必ず処理されるようウェイト=1
    LD (IX+0),1
    LD A,(SOUNDDRV_TMP_BIT)
    LD E,A
    LD A,(SOUNDDRV_ACTIVE_MASK)
    OR E
    LD (SOUNDDRV_ACTIVE_MASK),A
    LD A,(SOUNDDRV_TMP_FLAG)
    OR A
    JR Z,SOUNDDRV_INITWK_CONST
    LD A,(SOUNDDRV_SFX_MASK)
    OR C
    LD (SOUNDDRV_SFX_MASK),A
    JR SOUNDDRV_INITWK_CONST

SOUNDDRV_INITWK_INACTIVE:
    ; アドレスなし: ウェイト=0 (未登録)
    LD (IX+0),0
    LD A,(SOUNDDRV_TMP_BIT)
    CPL
    LD E,A
    LD A,(SOUNDDRV_ACTIVE_MASK)
    AND E
    LD (SOUNDDRV_ACTIVE_MASK),A
    LD A,(SOUNDDRV_TMP_FLAG)
    OR A
    JR Z,SOUNDDRV_INITWK_CONST
    LD A,C
    CPL
    LD E,A
    LD A,(SOUNDDRV_SFX_MASK)
    AND E
    LD (SOUNDDRV_SFX_MASK),A

SOUNDDRV_INITWK_CONST:
    ; ミキシング初期値 %11 (Tone/NoiseともOFF) をR7のビット位置にシフトして保持
    ; bit7にはSFXフラグを入れる
    LD A,C
    ADD A,A
    ADD A,A
    ADD A,A                         ; Noiseビット位置
    OR C                            ; Toneビット位置
    LD E,A
    LD A,(SOUNDDRV_TMP_FLAG)
    OR E
    LD (IX+9),A

    ; PSGレジスタ番号を事前計算して保持
    LD A,3
    SUB B                           ; A = チャンネル番号 (0-2)
    LD E,A
    ADD A,A
    LD (IX+11),A                    ; トーンレジスタ番号 (0/2/4)
    LD A,E
    ADD A,8
    LD (IX+12),A                    ; ボリュームレジスタ番号 (8/9/10)
    LD (IX+13),C                    ; チャンネルマスク

    LD DE,SOUNDDRV_WORK_DATASIZE
    ADD IX,DE
    SLA C
    DEC B
    JP NZ,SOUNDDRV_INITWK_L1
    RET


; ====================================================================================================
; PLAY STOP
; ====================================================================================================
SOUNDDRV_STOP:
    DI
    PUSH AF
    PUSH BC
    PUSH DE
    PUSH HL
    PUSH IX
    PUSH IY

    LD A,(SOUNDDRV_STATE)
    AND SOUNDDRV_STATE_PAUSE        ; 一時停止状態は保持する
    LD (SOUNDDRV_STATE),A

    ; ■全PSGチャンネルのボリュームを0にする (従来版と同じくR10,R9,R8の順)
    LD B,3
SOUNDDRV_STOP_L1:
    LD A,B
    ADD A,7
    OUT ($A0),A
    XOR A
    OUT ($A1),A
    DJNZ SOUNDDRV_STOP_L1

    ; ■全トラックのウェイトをクリア (0=未登録)
    LD HL,SOUNDDRV_BGMWK
    LD B,6
    LD DE,SOUNDDRV_WORK_DATASIZE
SOUNDDRV_STOP_L2:
    LD (HL),0
    ADD HL,DE
    DJNZ SOUNDDRV_STOP_L2

    XOR A
    LD (SOUNDDRV_ACTIVE_MASK),A
    LD (SOUNDDRV_SFX_MASK),A
    LD (SOUNDDRV_BGM_PRI),A
    LD (SOUNDDRV_SFX_PRI),A
    INC A
    LD (SOUNDDRV_MIX_DIRTY),A

    POP IY
    POP IX
    POP HL
    POP DE
    POP BC
    POP AF
    EI
    RET

; ====================================================================================================
; PLAY PAUSE
; ====================================================================================================
SOUNDDRV_PAUSE:
    DI
    PUSH AF

    LD A,(SOUNDDRV_STATE)
    CP SOUNDDRV_STATE_PAUSE
    JR NC,SOUNDDRV_PAUSE_EXIT       ; 一時停止状態であれば抜ける

    XOR SOUNDDRV_STATE_PAUSE
    LD (SOUNDDRV_STATE),A

SOUNDDRV_PAUSE_EXIT:
    POP AF
    EI
    RET

; ====================================================================================================
; PLAY RESUME
; ====================================================================================================
SOUNDDRV_RESUME:
    DI
    PUSH AF

    LD A,(SOUNDDRV_STATE)
    CP SOUNDDRV_STATE_PAUSE
    JR C,SOUNDDRV_RESUME_EXIT       ; 一時停止状態でなければ抜ける

    XOR SOUNDDRV_STATE_PAUSE
    LD (SOUNDDRV_STATE),A

    ; ノイズトーンをBGMトラック2,1,0の順に復元する (従来版と同じ順序・値)
    LD A,6
    OUT ($A0),A
    LD A,(SOUNDDRV_BGMWK+32+10)
    OUT ($A1),A
    LD A,6
    OUT ($A0),A
    LD A,(SOUNDDRV_BGMWK+16+10)
    OUT ($A1),A
    LD A,6
    OUT ($A0),A
    LD A,(SOUNDDRV_BGMWK+10)
    OUT ($A1),A

SOUNDDRV_RESUME_EXIT:
    POP AF
    EI
    RET


; ====================================================================================================
; DRIVER EXECUTE
; ウェイト確認をインライン展開し、ウェイトがゼロになったトラックだけ本体を呼ぶ。
; ====================================================================================================
SOUNDDRV_EXEC:
    LD A,(SOUNDDRV_STATE)
    OR A
    JP Z,SOUNDDRV_EXIT              ; 停止中なら抜ける
    CP SOUNDDRV_STATE_PAUSE
    JR NC,SOUNDDRV_EXEC_PAUSE       ; 一時停止中

    ; ■BGMトラック0 (ChA)
    LD HL,SOUNDDRV_BGMWK
    LD A,(HL)
    OR A
    JR Z,SOUNDDRV_EXEC_BGM0_SKIP
    DEC (HL)
    JR NZ,SOUNDDRV_EXEC_BGM0_SKIP
    LD BC,$0001                     ; B=0:BGM / C=チャンネルマスク
    CALL SOUNDDRV_CHEXEC
SOUNDDRV_EXEC_BGM0_SKIP:

    ; ■BGMトラック1 (ChB)
    LD HL,SOUNDDRV_BGMWK+16
    LD A,(HL)
    OR A
    JR Z,SOUNDDRV_EXEC_BGM1_SKIP
    DEC (HL)
    JR NZ,SOUNDDRV_EXEC_BGM1_SKIP
    LD BC,$0002
    CALL SOUNDDRV_CHEXEC
SOUNDDRV_EXEC_BGM1_SKIP:

    ; ■BGMトラック2 (ChC)
    LD HL,SOUNDDRV_BGMWK+32
    LD A,(HL)
    OR A
    JR Z,SOUNDDRV_EXEC_BGM2_SKIP
    DEC (HL)
    JR NZ,SOUNDDRV_EXEC_BGM2_SKIP
    LD BC,$0004
    CALL SOUNDDRV_CHEXEC
SOUNDDRV_EXEC_BGM2_SKIP:

SOUNDDRV_EXEC_SFX:
    ; ■SFXトラック0 (ChA)
    LD HL,SOUNDDRV_SFXWK
    LD A,(HL)
    OR A
    JR Z,SOUNDDRV_EXEC_SFX0_SKIP
    DEC (HL)
    JR NZ,SOUNDDRV_EXEC_SFX0_SKIP
    LD BC,$0101                     ; B=1:SFX / C=チャンネルマスク
    CALL SOUNDDRV_CHEXEC
SOUNDDRV_EXEC_SFX0_SKIP:

    ; ■SFXトラック1 (ChB)
    LD HL,SOUNDDRV_SFXWK+16
    LD A,(HL)
    OR A
    JR Z,SOUNDDRV_EXEC_SFX1_SKIP
    DEC (HL)
    JR NZ,SOUNDDRV_EXEC_SFX1_SKIP
    LD BC,$0102
    CALL SOUNDDRV_CHEXEC
SOUNDDRV_EXEC_SFX1_SKIP:

    ; ■SFXトラック2 (ChC)
    LD HL,SOUNDDRV_SFXWK+32
    LD A,(HL)
    OR A
    JR Z,SOUNDDRV_EXEC_SFX2_SKIP
    DEC (HL)
    JR NZ,SOUNDDRV_EXEC_SFX2_SKIP
    LD BC,$0104
    CALL SOUNDDRV_CHEXEC
SOUNDDRV_EXEC_SFX2_SKIP:

    ; ■ミキシングは変化したフレームだけ再計算する
    LD A,(SOUNDDRV_MIX_DIRTY)
    OR A
    CALL NZ,SOUNDDRV_SETPSG_MIXING

    ; ■全トラック終了チェック
    LD A,(SOUNDDRV_ACTIVE_MASK)
    OR A
    JR NZ,SOUNDDRV_EXIT
    LD A,(SOUNDDRV_STATE)
    AND ~SOUNDDRV_STATE_PLAY        ; 演奏中ビットのみクリア (一時停止ビットは保持)
    LD (SOUNDDRV_STATE),A

SOUNDDRV_EXIT:
    JP SOUNDDRV_H_TIMI_BACKUP

; ----------------------------------------------------------------------------------------------------
; 一時停止中: 全チャンネルをミュートし、SFXトラックだけ進める (従来版と同じ挙動)
; ----------------------------------------------------------------------------------------------------
SOUNDDRV_EXEC_PAUSE:
    LD A,8
    OUT ($A0),A
    XOR A
    OUT ($A1),A
    LD A,9
    OUT ($A0),A
    XOR A
    OUT ($A1),A
    LD A,10
    OUT ($A0),A
    XOR A
    OUT ($A1),A
    JR SOUNDDRV_EXEC_SFX

; ----------------------------------------------------------------------------------------------------
; トラックデータ再生処理
; IN  : HL = トラックワーク先頭 (ウェイトはゼロになっている)
;       B  = 0:BGM / 1:SFX
;       C  = チャンネルマスク (%001/%010/%100)
; 破壊: AF,DE,HL,IX (BCは保持する)
; ----------------------------------------------------------------------------------------------------
SOUNDDRV_CHEXEC:
    PUSH HL
    POP IX                          ; IX = ワーク先頭 (アンカー)
    INC HL
    LD E,(HL)                       ; DE = 次に読むシーケンスデータのアドレス
    INC HL
    LD D,(HL)

SOUNDDRV_CHEXEC_FETCH:
    LD A,(DE)
    INC DE
    CP $FF
    JP Z,SOUNDDRV_CHEXEC_END        ; データ終端
    CP $FE
    JR NZ,SOUNDDRV_CHEXEC_DISPATCH
    ; ループ先頭に戻る。戻り先のバイトは終端判定せずに処理する (従来版と同じ)
    LD E,(IX+3)
    LD D,(IX+4)
    LD A,(DE)
    INC DE

SOUNDDRV_CHEXEC_DISPATCH:
    CP 200
    JR C,SOUNDDRV_CHEXEC_NOTE       ; 0-199: ノート (仕様上は0-95)
    CP 216
    JR C,SOUNDDRV_CHEXEC_VOLUME     ; 200-215: ボリューム
    CP 219
    JR C,SOUNDDRV_CHEXEC_CMD216     ; 216:ノイズ / 217:ミキシング / 218:デチューン
    CP 253
    JP Z,SOUNDDRV_CHEXEC_CMD253     ; 253: ループ開始位置
    JR SOUNDDRV_CHEXEC_VOLUME       ; 219-252,254,255は従来版と同じくボリューム扱い

; ----------------------------------------------------------------------------------------------------
; ノート処理
; ----------------------------------------------------------------------------------------------------
SOUNDDRV_CHEXEC_NOTE:
    PUSH BC
    LD B,0
    LD C,A
    LD HL,SOUNDDRV_TONETBL
    ADD HL,BC
    ADD HL,BC                       ; トーンデータは2byte
    LD A,(HL)
    SUB (IX+5)                      ; デチューン値を減算 (下位のみ、従来版と同じ)
    LD (IX+6),A                     ; トーン下位
    INC HL
    LD A,(HL)
    LD (IX+7),A                     ; トーン上位
    POP BC

    ; BGMで、対応チャンネルのSFXが再生中ならトーンを設定しない
    LD A,B
    OR A
    JR NZ,SOUNDDRV_CHEXEC_NOTE_WRITE
    LD A,(SOUNDDRV_SFX_MASK)
    AND C
    JR NZ,SOUNDDRV_CHEXEC_NOTE_LEN

SOUNDDRV_CHEXEC_NOTE_WRITE:
    LD A,(IX+11)                    ; トーンレジスタ番号
    OUT ($A0),A
    LD A,(IX+6)                     ; トーン下位
    OUT ($A1),A
    LD A,(IX+11)
    INC A
    OUT ($A0),A
    LD A,(IX+7)                     ; トーン上位
    OUT ($A1),A

SOUNDDRV_CHEXEC_NOTE_LEN:
    CALL SOUNDDRV_FETCH_PARAM       ; A = 音長
    OR A
    JR NZ,SOUNDDRV_CHEXEC_NOTE_LEN_OK
    DEC A                           ; 音長0は仕様外。255として扱う
SOUNDDRV_CHEXEC_NOTE_LEN_OK:
    LD (IX+0),A                     ; ウェイトカウンタ
    LD (IX+1),E                     ; シーケンスポインタを書き戻す
    LD (IX+2),D
    RET

; ----------------------------------------------------------------------------------------------------
; コマンド: 200-215 (ボリューム)
; ----------------------------------------------------------------------------------------------------
SOUNDDRV_CHEXEC_VOLUME:
    SUB 200
    LD (IX+8),A                     ; ボリューム値をワークに保存

    LD A,B
    OR A
    JR NZ,SOUNDDRV_CHEXEC_VOLUME_WRITE
    LD A,(SOUNDDRV_SFX_MASK)
    AND C
    JP NZ,SOUNDDRV_CHEXEC_FETCH     ; SFX再生中はBGMのボリュームを設定しない

SOUNDDRV_CHEXEC_VOLUME_WRITE:
    LD A,(IX+12)                    ; ボリュームレジスタ番号
    OUT ($A0),A
    LD A,(IX+8)                     ; ボリューム値
    OUT ($A1),A
    JP SOUNDDRV_CHEXEC_FETCH

; ----------------------------------------------------------------------------------------------------
; コマンド: 216 (ノイズトーン) / 217 (ミキシング) / 218 (デチューン)
; ----------------------------------------------------------------------------------------------------
SOUNDDRV_CHEXEC_CMD216:
    CP 216
    JR Z,SOUNDDRV_CHEXEC_CMD216_DO
    CP 217
    JR Z,SOUNDDRV_CHEXEC_CMD217_DO
    ; 218: デチューン
    CALL SOUNDDRV_FETCH_PARAM
    LD (IX+5),A
    JP SOUNDDRV_CHEXEC_FETCH

SOUNDDRV_CHEXEC_CMD216_DO:
    CALL SOUNDDRV_FETCH_PARAM
    LD (IX+10),A                    ; ノイズトーン値をワークに保存
    LD H,A
    LD A,6
    OUT ($A0),A
    LD A,H
    OUT ($A1),A                     ; 従来版と同じくSFX再生中でも無条件に設定
    JP SOUNDDRV_CHEXEC_FETCH

SOUNDDRV_CHEXEC_CMD217_DO:
    CALL SOUNDDRV_FETCH_PARAM       ; A = ミキシング値 (bit0=Tone,bit1=Noise, 1=OFF)
    LD H,0
    BIT 0,A
    JR Z,SOUNDDRV_CHEXEC_CMD217_1
    LD H,C                          ; Toneビット位置
SOUNDDRV_CHEXEC_CMD217_1:
    BIT 1,A
    JR Z,SOUNDDRV_CHEXEC_CMD217_2
    LD A,C
    ADD A,A
    ADD A,A
    ADD A,A                         ; Noiseビット位置
    OR H
    LD H,A
SOUNDDRV_CHEXEC_CMD217_2:
    LD A,(IX+9)
    AND $80                         ; SFXフラグを保持
    OR H
    LD (IX+9),A
    LD A,1
    LD (SOUNDDRV_MIX_DIRTY),A
    JP SOUNDDRV_CHEXEC_FETCH

; ----------------------------------------------------------------------------------------------------
; コマンド: 253 (ループ開始位置)
; ----------------------------------------------------------------------------------------------------
SOUNDDRV_CHEXEC_CMD253:
    LD (IX+3),E                     ; 現在のシーケンスポインタをループ先頭にする
    LD (IX+4),D
    JP SOUNDDRV_CHEXEC_FETCH

; ----------------------------------------------------------------------------------------------------
; データ終端処理
; ----------------------------------------------------------------------------------------------------
SOUNDDRV_CHEXEC_END:
    LD A,1
    LD (SOUNDDRV_MIX_DIRTY),A
    LD A,B
    OR A
    JR NZ,SOUNDDRV_CHEXEC_END_SFX

    ; ■BGM終了: ACTIVE_MASKの対応ビットを落とす
    LD A,C
    CPL
    LD H,A
    LD A,(SOUNDDRV_ACTIVE_MASK)
    AND H
    LD (SOUNDDRV_ACTIVE_MASK),A
    LD A,C
    CP %00000001
    RET NZ
    XOR A                           ; トラック0終了でBGM優先度をクリア (従来版と同じ)
    LD (SOUNDDRV_BGM_PRI),A
    RET

SOUNDDRV_CHEXEC_END_SFX:
    ; ■SFX終了: ACTIVE_MASK / SFX_MASKの対応ビットを落とす
    LD A,C
    ADD A,A
    ADD A,A
    ADD A,A
    CPL
    LD H,A
    LD A,(SOUNDDRV_ACTIVE_MASK)
    AND H
    LD (SOUNDDRV_ACTIVE_MASK),A
    LD A,C
    CPL
    LD H,A
    LD A,(SOUNDDRV_SFX_MASK)
    AND H
    LD (SOUNDDRV_SFX_MASK),A
    LD A,C
    CP %00000001
    JR NZ,SOUNDDRV_CHEXEC_END_RESTORE
    XOR A                           ; トラック0終了でSFX優先度をクリア (従来版と同じ)
    LD (SOUNDDRV_SFX_PRI),A

SOUNDDRV_CHEXEC_END_RESTORE:
    ; 一時停止中は復元しない (従来版と同じ)
    LD A,(SOUNDDRV_STATE)
    AND SOUNDDRV_STATE_PAUSE
    RET NZ

    ; 対応するBGMトラックの状態を復元する (SFXワークの48byte手前がBGMワーク)
    LD DE,-48
    ADD IX,DE
    LD A,6
    OUT ($A0),A
    LD A,(IX+10)                    ; ノイズトーン
    OUT ($A1),A
    LD A,(IX+12)                    ; ボリュームレジスタ番号
    OUT ($A0),A
    LD A,(IX+8)                     ; ボリューム
    OUT ($A1),A
    LD A,(IX+11)                    ; トーンレジスタ番号
    OUT ($A0),A
    LD A,(IX+6)                     ; トーン下位
    OUT ($A1),A
    LD A,(IX+11)
    INC A
    OUT ($A0),A
    LD A,(IX+7)                     ; トーン上位
    OUT ($A1),A
    RET

; ----------------------------------------------------------------------------------------------------
; コマンドパラメータ/音長の取得
; IN  : DE = シーケンスポインタ, IX = ワーク先頭
; OUT : A = データ, DE = 次のシーケンスポインタ
;       $FFの場合はポインタを進めずに$FFを返す (従来版のGETNEXTDATAと同じ)
;       $FEの場合はループ先頭のバイトを返す
; 破壊: AF,DE (BC,HL,IXは保持)
; ----------------------------------------------------------------------------------------------------
SOUNDDRV_FETCH_PARAM:
    LD A,(DE)
    CP $FF
    RET Z
    INC DE
    CP $FE
    RET NZ
    LD E,(IX+3)
    LD D,(IX+4)
    LD A,(DE)
    INC DE
    RET

; ----------------------------------------------------------------------------------------------------
; ミキシング (PSGレジスタ7) 設定処理。変化があったフレームだけ呼ばれる。
; チャンネルごとに、SFX再生中ならSFX、そうでなければBGM、どちらもなければOFF。
; ワークのミキシング値はR7のビット位置にシフト済みなのでORするだけ。
; ----------------------------------------------------------------------------------------------------
SOUNDDRV_SETPSG_MIXING:
    ; ChA
    LD A,(SOUNDDRV_SFX_MASK)
    AND %00000001
    JR NZ,SOUNDDRV_SETPSG_MIXING_SFX0
    LD A,(SOUNDDRV_ACTIVE_MASK)
    AND %00000001
    JR Z,SOUNDDRV_SETPSG_MIXING_OFF0
    LD A,(SOUNDDRV_BGMWK+9)
    JR SOUNDDRV_SETPSG_MIXING_HAVE0
SOUNDDRV_SETPSG_MIXING_SFX0:
    LD A,(SOUNDDRV_SFXWK+9)
    JR SOUNDDRV_SETPSG_MIXING_HAVE0
SOUNDDRV_SETPSG_MIXING_OFF0:
    LD A,%00001001
SOUNDDRV_SETPSG_MIXING_HAVE0:
    AND %00111111
    LD E,A

    ; ChB
    LD A,(SOUNDDRV_SFX_MASK)
    AND %00000010
    JR NZ,SOUNDDRV_SETPSG_MIXING_SFX1
    LD A,(SOUNDDRV_ACTIVE_MASK)
    AND %00000010
    JR Z,SOUNDDRV_SETPSG_MIXING_OFF1
    LD A,(SOUNDDRV_BGMWK+16+9)
    JR SOUNDDRV_SETPSG_MIXING_HAVE1
SOUNDDRV_SETPSG_MIXING_SFX1:
    LD A,(SOUNDDRV_SFXWK+16+9)
    JR SOUNDDRV_SETPSG_MIXING_HAVE1
SOUNDDRV_SETPSG_MIXING_OFF1:
    LD A,%00010010
SOUNDDRV_SETPSG_MIXING_HAVE1:
    AND %00111111
    OR E
    LD E,A

    ; ChC
    LD A,(SOUNDDRV_SFX_MASK)
    AND %00000100
    JR NZ,SOUNDDRV_SETPSG_MIXING_SFX2
    LD A,(SOUNDDRV_ACTIVE_MASK)
    AND %00000100
    JR Z,SOUNDDRV_SETPSG_MIXING_OFF2
    LD A,(SOUNDDRV_BGMWK+32+9)
    JR SOUNDDRV_SETPSG_MIXING_HAVE2
SOUNDDRV_SETPSG_MIXING_SFX2:
    LD A,(SOUNDDRV_SFXWK+32+9)
    JR SOUNDDRV_SETPSG_MIXING_HAVE2
SOUNDDRV_SETPSG_MIXING_OFF2:
    LD A,%00100100
SOUNDDRV_SETPSG_MIXING_HAVE2:
    AND %00111111
    OR E
    OR %10000000                    ; bit7=1, bit6=0 (ジョイスティックポート方向)
    LD H,A
    LD A,7
    OUT ($A0),A
    LD A,H
    OUT ($A1),A
    XOR A
    LD (SOUNDDRV_MIX_DIRTY),A
    RET


; ====================================================================================================
; 定数エリア
; ====================================================================================================
SECTION rodata_user

SOUNDDRV_STATE_STOP:    EQU 0
SOUNDDRV_STATE_PLAY:    EQU 1
SOUNDDRV_STATE_PAUSE:   EQU 2

SOUNDDRV_WORK_DATASIZE: EQU 16      ; 1トラックのワークエリアサイズ

; ----------------------------------------------------------------------------------------------------
; トーンテーブル
; ----------------------------------------------------------------------------------------------------
SOUNDDRV_TONETBL:
;          C   C+    D   D+    E    F   F+    G   G+    A   A+    B
	dw  3420,3229,3047,2876,2715,2562,2419,2283,2155,2034,1920,1812 ;o1  0〜 11
	dw  1710,1614,1524,1438,1357,1281,1209,1141,1077,1017, 960, 906 ;o2 12〜 23
	dw   855, 807, 762, 719, 679, 641, 605, 571, 539, 508, 480, 453 ;o3 24〜 35
	dw   428, 404, 381, 360, 339, 320, 302, 285, 269, 254, 240, 226 ;o4 36〜 47
	dw   214, 202, 190, 180, 170, 160, 151, 143, 135, 127, 120, 113 ;o5 48〜 59
	dw   107, 101,  95,  90,  85,  80,  76,  71,  67,  64,  60,  57 ;o6 60〜 71
	dw    53,  50,  48,  45,  42,  40,  38,  36,  34,  32,  30,  28 ;o7 72〜 83
	dw    27,  25,  24,  22,  21,  20,  19,  18,  17,  16,  15,  14 ;o8 84〜 95


; ====================================================================================================
; ワークエリア
; トラックワーク (16byte) のレイアウト:
;   +0  ウェイトカウンタ (0=未登録/終了)
;   +1  次に読むシーケンスデータのアドレス
;   +3  ループ先頭アドレス
;   +5  デチューン
;   +6  トーン下位
;   +7  トーン上位
;   +8  ボリューム
;   +9  ミキシング (R7ビット位置にシフト済み) + bit7:SFXフラグ
;   +10 ノイズトーン
;   +11 トーンレジスタ番号 (0/2/4)
;   +12 ボリュームレジスタ番号 (8/9/10)
;   +13 チャンネルマスク (%001/%010/%100)
;   +14 予備
;   +15 予備
; ====================================================================================================
SECTION bss_user

SOUNDDRV_WORKAREA:
SOUNDDRV_H_TIMI_BACKUP:
    DEFS 5

SOUNDDRV_STATE:
    DB  SOUNDDRV_STATE_STOP

SOUNDDRV_ACTIVE_MASK:
    DB  0
SOUNDDRV_SFX_MASK:
    DB  0
SOUNDDRV_MIX_DIRTY:
    DB  0
SOUNDDRV_BGM_PRI:
    DB  0
SOUNDDRV_SFX_PRI:
    DB  0
SOUNDDRV_TMP_FLAG:
    DB  0
SOUNDDRV_TMP_BIT:
    DB  0

SOUNDDRV_BGMWK:
    DEFS SOUNDDRV_WORK_DATASIZE*3

SOUNDDRV_SFXWK:
    DEFS SOUNDDRV_WORK_DATASIZE*3
