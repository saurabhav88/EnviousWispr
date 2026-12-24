/// Names that are not said as they are written (#5556 part 3), each with one or two respellings in plain
/// English letters. `ow` is the sound in "cow". A name is here only when the letter rules of
/// `ScreenNameSound` read it wrong.
enum ScreenHardNames {
  static let respellings: [String: [String]] = Dictionary(
    list.split(whereSeparator: \.isWhitespace).map { entry in
      let sides = entry.split(separator: ":")
      return (String(sides[0]), sides[1].split(separator: "+").map(String.init))
    }, uniquingKeysWith: { first, _ in first })

  private static let list = """
    aage:awwa aaliyah:aaleeyu aase:awsa abcde:absidee abdelrahman:abderahman abe:aabay abebe:aabebay
    abergavenny:abergenee acar:ajar acciaioli:achayolee achieng:aacheeeng adaeze:aadaayzay adeyemi:aadayyemee
    adrien:adreean afua:aafooaa agarwal:ugerwaal+agerwol agbayani:aagbaayaanee aggarwal:ugerwaal+agerwol
    agius:ajoos agnew:agnyoo agnieszka:agnyeshka aguirre:agiray agus:aagoos agyeman:aajaymaan
    ahluwalia:aaloowaaliu ahmed:akmed ahuja:aahooju ailbhe:alva aine:awnya aisha:igheesha+eyeeshu+ayeeshu
    akshay:ukshay akua:aakooaa alasdair:alister alcester:olster aleigha:uleeu alejandra:aleandra alice:aleeche
    alivia:ulivee+uleeveeu aliyu:aaleeyoo alnwick:anik amira:ameera amit:umit+ameet andras:ondrash+andrash
    andre:ondray andree:ondray andriy:andree andrzej:anjay andrzejewski:anjayefskee ane:anay
    angelique:onzhayleek anil:uneel anirudh:unirood anjali:unjulee anke:onka anstruther:aynster antoine:ontwan
    anushka:unooshku aodhan:aydan+aygan aoghan:oogan aoi:owee aoibhe:ayva aoibheann:ayveen aoibheanne:ayveen
    aoibhinn:ayveen aoki:owkee aonghas:oonus arantxa:aranchah araujo:arowzhoo archambault:arshomboa
    ariel:areeyel arnau:arnow arnaud:arnoa aroha:aaroahaa arora:uroaru arundhati:aroondutee asa:awsa
    asamoah:aasaamoaaa asgeir:owsgayr asia:asha aslaug:aslowg asmund:osmoond assuncao:asoonsow aubert:oabair
    aurelie:oaraylee aurelien:oaraylyen ausra:owshra avani:uvunee awa:aawaa ayesha:aayshu+eyeeshu
    ayodele:ighoadaylay aysegul:ayshegool aziz:azeez azpilicueta:athpeelikwayta azzopardi:atsopardee
    babajide:baabaajeeday baig:beg balazs:balazh bandara:bundaaru baptista:bateesta baris:barish
    bartlomiej:bartwomyay basia:basha bastien:bastyan basu:bosoo+baasoo beat:bayat beathag:behag
    beatrice:bayatreeche beaulieu:byoolee beirne:bern belanger:baylonzhay belvoir:beever benes:benesh
    berkeley:barklee+berklee berwick:berik betws:betoos bhatt:but bhattacharya:butaachaaryu bhattarai:buturigh
    bhavesh:buvaysh bhutto:bootoa bicester:bister bjarne:byarna blaithin:blawheen blanc:blon
    blanchard:blonshar blaszczyk:bwashchik blathnaid:blawnid bleddyn:blethin boateng:bwaateng+boaateng
    bohun:boon boleslaw:boleswaf bonnet:bonay borges:borzhes borivoj:borzhivoy bouchard:booshar
    boucher:booshay bouchier:bowcher bourchier:bowcher bowen:boawen boyer:bwayay breathnach:branak
    breno:braynoo brigitte:breezheet bronagh:broana brougham:broom buchanan:byookanan buhagiar:booajar
    bui:booee+boy burcu:boorjoo busra:booshra buthelezi:bootaylayzee cabdi:abdee cagla:chala caglar:chalar
    cagri:chaaree cahill:kayhil caio:kighoo caius:keez camille:kameey can:jan canan:janan cansu:jansoo
    cao:tsow+kow caoilfhinn:keelin caoilte:keelcha caoimhe:kweeva caoimhin:keeveen capucine:kapyooseen
    caruana:karwana carvalho:karvalyoo catalin:katuleen cathal:kahal cathaoir:kaheer catriona:katreena
    caua:kowa ceausescu:chowsheskoo cecchini:chekeenee cedric:saydreek celine:sayleen celyn:kelin cem:jem
    ceren:jeren cerys:kerris cesar:sayzar chaim:highim+kighim chaitanya:chaytunyu chaiyaporn:chighyaapawn
    chakraborty:chukruboartee champagne:shampayn chana:hana charalambos:haralambos charalambous:haralamboos
    charpentier:sharpontyay chau:chow chaudhary:chowdree chaudhry:chowdree chaudhuri:chowdooree chava:hava
    cheikh:shek chen:chun cheung:churng+chung chevalier:shevalyay chidi:cheedee chinedu:chinaydoo
    chinwe:chinway chipo:cheepoa chiswick:chizik chiu:chyoo chmielewski:hmyelefskee choe:choy
    cholmondeley:chumlee chopra:choapru choudhury:chowdree chow:chow chretien:kraytyen christos:hreestos
    chrysoula:hrisoola chukwuemeka:chookwooaymekaa ciampi:champee ciantar:chantar ciaran:keeran
    ciarnan:keernan cicchetti:chikettee cieslak:cheshlak ciobanu:chobanoo ciorstaidh:kirstee ciro:cheero
    cisneros:seesnairoas ciwan:jiwan claudia:klowdia claverhouse:klayverz clemence:klaymons clement:klaymon
    clodach:kloada clodagh:kloada cockburn:koaburn coelho:kwelyoo coen:koon cohen:koan coinneach:kunyak
    colclough:koaklee colm:kolum colquhoun:kahoon conceicao:konsaysow conchobhar:kroohoor+konor
    consuelo:konswayloa corentin:korontan cote:koatay coughlan:koklan crichton:krighton csaba:chaba
    csilla:chilla cui:tsway+kooee culzean:kulayn cunha:koonya cusack:kyoosak cuyper:kighper cynan:kunan
    cyril:seereel czarnecki:charnetskee czeslaw:cheswaf czeslawa:cheswava dabrowski:dombrofskee+dabrowskee
    daithi:dahee dalhousie:dalhowzee dalziel:deeel damilola:daameeloalaa daquan:dukwon darragh:dara
    darshan:durshun debruijn:debrown debruyne:debroyna deng:dung denis:denee dequan:daykwon deschamps:dayshon
    deshmukh:dayshmook deshpande:dayshpaanday desjardins:dayzhardan despoina:despeena devika:dayviku
    dewi:daywee dhaliwal:dawleewaal dhruv:droov diarmuid:deermid didier:deedyay dimitrov:dimeetrof diop:joap
    diouf:joof dissanayake:disunighukay dizon:deeson djokovic:jokovich djordje:jorje djordjevic:jorjevich
    doan:dwaan+dwan dogan:doan doherty:dokerty dominique:domineek donagh:duna dong:doong donncha:dunaka
    donoghue:dunahyoo duan:dwaan dube:doobay dubey:doobay dubois:doobwa duc:dook dumont:doomon
    dung:yoong+zoong duong:yurng+zoong durand:dooron dusan:dooshan dutta:dutu duval:doovawl duy:dwee+yooee
    dvorak:dvorzhak+vorzhak dwyane:dwayn eabha:ayva eachann:yakan eamon:ayman edouard:aydwar eduardo:edwardoa
    eero:airoa eeva:ayva efa:eva egle:egla eilidh:aylee eilis:aylish eimear:eemer eirini:eereenee
    eithne:ethna+enya eivind:ayvin eleftheria:eleftheree eleri:elairee ellul:ellool eloise:eloweez
    elzbieta:elzhbyeta eman:eeman emer:eemer emile:aymeel emilie:aymeelee enrique:enreekay enriquez:enreekes
    eoghan:oawen eoghann:yoawan eoin:oawen erdogan:erdoan+erdowan esposito:espozeeto eszter:ester
    etienne:aytyen etxeberria:echeberea eugene:yoojeen+uzhen eunji:oonjee evgenia:yevgenya eyjolfur:ayolvur
    eze:ayzay ezequiel:esekyel fabien:fabyan faleafa:faalayaafaa fall:fawl farkas:farkash farquhar:farker
    farquharson:farkerson faumuina:fowmooeenaa fearchar:feraker featherstonehaugh:fetherstanhaw femke:femka
    feng:fung fiadh:feea fiennes:fighnz filip:feeleep fionn:fyun+fin fionnuala:finoola fionnula:finoola
    fleur:fler floor:floar florea:florya florent:floron folasade:foalaashaaday fontenot:fontenoa
    fournier:foornyay francesca:franchayska francoise:fronswaz frantisek:franteeshek frauke:frowka
    frederikke:fredreeka frome:froom fung:foong funmilayo:foonmeelighoa gaelle:gayel gaillard:gayar
    gaizka:gighska gallagher:galaher gallegos:gayaygoas galvez:galves gao:gow garnier:garnyay gaspard:gaspar
    gauci:gowchee gauthier:goatyay+goathyay gcina:geenaa gearoid:garoad geert:kairt genaro:henaroa
    genevieve:zhonveeev geoghegan:gaygan georgios:yorgeeos georgiou:yoryoo+jorjoo geraldo:zheraldoo
    gerard:zherar gerardo:herardoa gergely:gergay german:hairman gerrit:herit gheorghe:jorj+yorgay
    gheorghiade:yorgyade gheorghiu:yorgyoo ghislaine:geelen ghosh:goash giacomo:jakomo giang:zaang+yang
    gianmarco:janmarko gianni:janee giannis:yanis giedre:gyedre gijs:highs+kighs gilberto:heelbairtoa
    gilles:zheel gioia:joya giorgos:yorgos girard:zheerar gisela:heesela gisele:zheezelee
    giselle:zheezel+jizel giuseppe:joozeppee gjoni:joanee glamis:glahmz gloucester:gloster glowacki:gwovatskee
    glyndwr:glindoor goel:goayl goeran:yeran goethe:gerta gokce:gurkche gokhan:gurkhan gomes:goamsh+goams
    goncalo:gonsaloo goncalves:gonsalvesh+gonsalves gonzalez:gonsales goossens:koasens+goosenz goran:yeran
    gosia:gosha goto:goatoa gough:gof goulet:goolay gower:gor goyal:goayl gracelyn:grayslin
    graciela:graseeayla grainne:grawnya greenwich:grenich greig:greg grewal:graywaal gruffydd:grifith
    guadalupe:gwadaloopay guardiola:gwardeeoala gudmundur:gveethmundur gudny:gveethnee gudrun:goodroon
    guenole:gaynolay guerin:gayran guglielmo:goolyelmo guido:gweedo guilherme:geelyairmee guillaume:geeoam
    guillem:geeyem guillemette:geeyemet guillermo:geeyairmoa guillot:geeoa guimaraes:geemarighnsh
    gunawardena:goonuwardunu guo:gwaw+gooaw guro:gooroa gurung:gooroong gutierrez:gootyairez guto:gitoa
    guus:hews+goos guzman:goosman gwenllian:gwenthleean gyawali:gyuwaalee gyorgy:joorj+dyurd
    gyula:joola+dyoola haakon:hawkoon hadjiioannou:hajeeyoanoo hadzic:hajich hafiz:haafis
    haile:highlee+highlay hajek:hiyek hakon:hawkoon hamza:humzu hannele:hanela haris:harees harish:hureesh
    harwich:harich havard:hawvar hayashi:haayaashee hebert:aybair hector:ektor heike:highka heitor:aytor
    heledd:heleth helene:aylen heloise:ayloweez hemant:haymunt henrique:enreekee herath:hayrut hernan:airnan
    hernandez:airnandez hertford:harferd herve:airvay hideo:heedayoa hieu:hyoo hilda:ilda hirsch:hersh
    hiwa:heewa hjorth:yort hoang:hwaang hodzic:hojich hojgaard:hoygor holborn:hoaben home:hyoom hong:hoong
    horacio:oarasyoa hough:huf+how howells:howelz hoxha:hoja hrafn:rapn hrvoje:hurvoye hsieh:shyeh
    huang:hwaang huber:hoober huda:hooda huerra:wera huerta:wairta hui:hooee humberto:oombairtoa hung:hoong
    huong:hoong+hurng huub:hewb huw:hyoo huygens:highgenz hyvonen:hewvernen hywel:howel iain:eeen
    iarlaith:eerla ibanez:eebanyez ide:eeda ido:eedo iestyn:yestin ieuan:yayan+yighan ifan:eevan
    ifeanyi:eefaanyee ifeoluwa:eefayoaloowaa ignasi:eegnazee ikechukwu:eekaychookwoo iker:eeker ilic:eelich
    ilunga:eeloongaa ilya:eelya iman:eeman inaki:inyakee ines:eeness innes:inis inoue:inooay ioan:yoan
    ioana:yoana ioannis:yoanis ioannou:yoanoo ion:yon ionescu:yonesskoo ionut:yonoots iorwerth:yorwerth
    ipek:eepek iqra:ikru iratxe:eerachay irem:eerem ireneusz:eerenayoosh iria:eereea isabeau:eezaboa
    iseabail:ishbel ishaan:ishawn isidro:eeseedroa isil:ishil islay:ighla ismail:ismayeel istvan:ishtvan
    itai:eetigh ito:eetoa ivan:eevan ivanov:eevanof iwan:yooan iwo:eevo iyengar:ayyengar+ighengar iyer:ighyer
    izaiah:ighzayu izaro:eesaroa izayah:ighzayu jacques:zhak jacquez:jaakez jakob:yakop
    jakubowski:yakoobofskee janiyah:juneeu jankauskas:yankowskas janne:yana jaquan:jukwon jaqueline:zhakeeleen
    jaroslaw:yaroswaf jaume:zhowma jayawardena:jayuwardunu jayesh:juyaysh jazmin:hasmeen jean:zhon jeanne:zhan
    jedrzej:yenjay jejomar:hayhoamaar jelle:yela jeong:jung jeroen:yeroon jesus:jeezus jhun:joon
    jie:jyeh+jeeay jiri:yeerzhee+yirzhee jisoo:jeesoo jiwoo:jeewoo jiyeon:jeeyun joachim:yoaakim+wakim
    joakim:yoaakim+wakim joan:joaan joanna:yoana joao:zhwow+jwow joaquina:wakeena joep:yoop joerg:yerg
    johann:yoahan johannes:yoahanis jokull:yerkootl joni:yoanee joop:yoap joos:yoas joran:yuran jorg:yerg
    jorge:horhay jorgen:yern joseba:hoasayba josep:joozep josephine:joazefeen joshi:joashee joubert:zhoobair
    jowan:joawan juan:hwan+jwen+wan juana:hwana juarez:hwarez+warez juha:yooha juhasz:yoohas juho:yoohoa
    jukka:yooka jules:zhool julia:yoolia juliette:joolyet juozas:wozas juraj:yooray jurg:yoorg juri:yooree
    juric:yoorich juris:yooris jussi:yoosee justine:zhoosteen jyoti:joati jyrki:yewrkee kainoa:kighnoaa
    kalinowski:kaleenofskee kamakau:kaamaakow kamau:kaamow kasia:kasha katalin:kotaleen kaua:kowa
    kazimierz:kazhimyesh kealoha:kayaaloahaa keanu:keeaanoo+kayaanoo kehinde:kayinday keighley:keethlee
    kensa:kenza keogh:kyoa keola:kayoalaa ker:kar kerensa:kerenza kerouac:keroowak kerr:kair kerstin:shashtin
    keswick:kezik keynes:kaynz khachatryan:hachatryan khadija:hadeeja+kadeeju khaled:haled
    khalil:haleel+kuleel khanh:kawn khanna:kunu+kanu khloe:kloee khoa:kwaa khurana:kooraanu
    kierkegaard:keerkegor kinsleigh:kinzlee kipchoge:kipchoagay kirkcaldy:kirkawdee kiss:kish kjell:shel
    kjellberg:shelberg kjersti:shershtee kjetil:shetil knollys:noalz koc:koach koen:koon kofi:koafee
    kohli:koalee kolar:kolarzh kolodziej:kowojay kovacs:kovach kowalski:kowalskee kozlowski:kozwofskee
    kshitij:shitij kuang:kwaang kucharski:kooharskee kulkarni:koolkurnee kurt:koort kuznetsov:kooznetsof
    kwame:kwaamee+kwaamay kwiatkowski:kfyatkofskee kwon:kwun kyleigh:kighlee labhaoise:leesha lacroix:lakrwa
    lafleur:lafler lais:laees lakatos:lokotosh lakeisha:lukeeshu lambert:lombair laoise:leesha
    laszlo:lazloa+laslo latoya:lutoyu launceston:lawnsten laurent:loron lavigne:laveen lebihan:lebeeon
    leclerc:leklair lefebvre:lefevr+lefayv leicester:lester leominster:lemster leong:lyong leota:layoataa
    leung:lurng+leeung levesongower:loosongor levesque:lavek levi:leevigh lewandowski:lewandowskee lieke:leeka
    liga:leega liis:lees lina:leena lindiwe:lindeeway linnea:linaya lis:lees liu:lyoh+lyoo liv:leev
    llandudno:thlandidnoa llanelli:thlanethlee lleucu:thlaykee llinos:thlinos llio:thlee llion:thleeon
    llyr:thleer llywelyn:thlooelin loes:loos loke:looka london:lundun lopes:loapsh loughborough:lufbra
    loughnane:loknayn louis:looee louise:looeez lowri:lowree lozoya:loasoya lubomir:lyoobomeer luc:look
    lucie:lootsiya lucien:loosyan ludek:loodyek ludovica:loodoveeka lui:looee luigi:looeejee luis:looees
    luiz:looeez lukas:lookash lukasz:wookash luo:lwaw luong:lurng+loong lusine:looseene luuk:look lyu:lyoo
    lyudmila:lyoodmeela maaike:mighka macaraeg:maakaaraa maciej:machay maciejewski:machayefskee
    maeda:maayedaa+mighdaa mael:mayel maelle:mayel maes:mahs magalhaes:magalyighnsh magdalen:mawdlin
    mahajan:muhaajun mahesh:muhaysh mahon:mahn mainwaring:manering maire:mawra+moya mairead:mirayd mairi:maree
    mairin:mawreen maite:mightay majumdar:mujoomdar mak:muk makenna:mukenu malgorzata:mowgozhata
    malgosia:mowgosha malinowski:maleenofskee manish:muneesh manoj:munoaj marchand:marshon marcia:marsha
    marieke:mareeka marijke:marighka marjoribanks:marchbanks marquez:markez marylebone:marleboan matej:matay
    mateus:matayoos mateusz:matayoosh matheus:matayoos maughan:mawn mayank:muyunk mbappe:mbaapay+embaapay
    mbaye:embigh mccaffrey:makafree mccaughey:makahee mcculloch:makulok+makuluk mceniry:makeneree
    mcevoy:makevoy mcgahern:magahern mcgeough:magyoa mcgillivray:magilivree mcgrath:magra mckayla:mukaylu
    mcleish:makleesh mcleod:maklowd mcloughlin:makloklin mcmahon:makman+makmahon meadhbh:mayv mehra:mayru
    mehta:mayta+maytu mehul:mayhool meir:mayeer mendes:mendesh meng:mung menon:maynun menzies:mingis+menzeez
    merce:mairsay mercier:mersyay meredudd:meredith messiah:musighu meszaros:maysarosh mette:meta
    meunier:muhnyay mhairi:varee michaela:meekayela michaelides:meekaeleedees michal:meehal
    michalski:meehalskee michaud:meeshoa michele:meeshel mieke:meeka mifsud:meefsood mihaela:meehayela
    mihai:meehigh mika:meeka mikko:meekoa milica:meeleetsa milngavie:milguy mindaugas:mindowgas minseo:minsuh
    mireya:meeraya miroslaw:meeroswaf mirthe:meerta mkhize:mkeezay+emkeezay mkrtchyan:mukurtchyan
    moacir:mooaseer mohd:moahumud moloney:maloanee monique:moneek montserrat:monserat moray:muree
    morfudd:morvith moshe:moyshe+mosha mousehole:mowzel moyo:moayoa mrinal:mirnal mroz:mroos mthembu:emtemboo
    mueller:myooler muireann:mwiran muiris:mweerish+mwiris mukesh:mookaysh munoz:moonyoz munteanu:moontyanoo
    murilo:mooreeloo myfanwy:muvanwee nagy:noj+naj naoise:neesha narasimhan:nurusimhun natarajan:nutraajun
    ncube:noobay+enkoobay ndiaye:njigh+enjigh ndlovu:ndloavoo+endloavoo neha:nayhu nekane:nekanay
    nemec:nyemets nerea:neraya nevaeh:nuvayu neveah:nuvayu ngaire:nighree nghia:neeu ngoc:ngawp ngozi:engoazee
    nguyen:nwin nhung:nyoong niall:nighal+neel niambh:neev nilufar:neeloofar nino:neeno nisha:nishu
    njoroge:njoroagay+enjoroagay nneka:enekaa nogueira:nogayra nohea:noahayaa nokuthula:noakootoolaa noor:nor
    norwich:norich nowak:nowak nqobile:nkoabeelay nsimba:ensimbaa nuala:noola nunez:noonyez nur:noor
    nuria:nooreea nurul:noorool nuwan:noowun nwachukwu:nwaachookwoo nwosu:nwoasoo nygaard:neegor
    obiora:oabeeoaraa oceallaigh:oakalee oceane:oasayan ochoa:oachoaa odea:oadee odhrain:oaran odhran:oaran
    ogawa:oagaawaa ogulcan:oawooljan ogunleye:oagoonlayay oguz:oawooz oighrig:erik oihane:oyanay oisin:usheen
    okeke:oakaykay olivier:oleevyay olumide:oaloomeeday oluwaseun:oaloowaashayoon oluwatobi:oaloowaatoabee
    omer:urmer+oamer oonagh:oona oran:oaran oreilly:oarighlee orjan:eryan orlagh:orla osei:oasay
    otavio:oatavyoo otieno:oateeenoa ouellet:wellet owain:oawign owusu:oawoosoo oyvind:oyvin ozdemir:urzdemeer
    ozge:urzge ozgur:urzgoor ozlem:urzlem ozturk:urztoork padraig:pawrik padraigin:pawdrigeen pallavi:pulluvee
    panagiotis:panayotis panayiota:panayota par:pair parikh:pureek pau:pow pawel:pavew pawlowski:pavwofskee
    peadar:padder pelletier:peltyay pena:paynya peng:pung pepys:peeps per:pair perera:puraiyru petit:petee
    petrauskas:petrowskas pfeiffer:fighfer pfister:fister pham:fawm phuong:foong+furng pierluigi:pyerlooeejee
    pierre:pyair pietrzak:pyetshak pinho:peenyoo pooja:pooju popa:poapa popov:popof porntip:pawntip
    pospisil:pospeesheel poudel:powdel pranav:prunuv premysl:pshemisl prerna:prayrnu prochazka:prohaska
    proinsias:prunsheeas prys:prees przemek:pshemek przemyslaw:pshemiswaf przybylski:pshibilskee pugh:pyoo
    puig:pooch qian:chyen qiu:chyoh quang:wang queiroz:kayroz quentin:kontan quiambao:kyaambow quiana:keeaanu
    quijano:keehaanoa quintero:keentairoa quiroz:keeroas quoc:wok qureshi:kooreshee+kurayshee quynh:win
    radoslaw:radoswaf rafael:hafayel rafal:rafow raghunathan:ragoonaatun rahul:raahool raissa:higheesa
    rajagopal:raajugoapaal ralph:rayf ramesh:rumaysh rao:row ratnayake:rutnighukay ravi:ruvee reka:rayka
    remi:raymee remy:raymee ren:run renard:renar renato:henatoo rene:renay renee:renay reto:raytoa rhea:reeaa
    rhidian:ridean rhun:reen rhyder:righder rhys:rise ribeiro:heebayroo ricardo:heekardoo ricci:reechee
    richard:reeshar rie:reeay riikka:reeka ritu:reetoo rizky:riskee rocha:hosha rodrigo:hodreegoo
    rodriguez:rodreeges rogerio:hoazhairyoo rohan:roahun rohit:roahit rojas:roahas romanov:romanof
    ruadhan:rooawn ruaidhri:rory ruairidh:rooaree ruaridh:rooaree rui:rooee ruiz:rooees ruo:rwaw rusu:roosoo
    ruta:roota rutger:rutker ruthven:riven rutkowski:rootkofskee ruud:rood+rewd ryker:righker ryleigh:righlee
    ryota:ryoataa sadhbh:sighv sadia:saadiyaa saeed:sayeed+sighed saeid:sayeed sahin:shaheen sakura:sakooru
    salisbury:sawlzbree sana:sunu+saanu sandhu:sundoo sandys:sandz sanne:sana saorlaith:sairla
    sargsyan:sarkeesyan saxena:sakseynu scelzo:shelzo schwarz:shwarts sciberras:shiberas seamus:shaymus
    seanan:shanan seanie:shawnee sebastien:saybastyan sehgal:saygul seiuli:sayooolee selamawit:selaamaawit
    sen:shayn senan:shanan sengupta:shengoopta seojun:suhjoon seonaid:shoanay+shoanid seosamh:shoasav
    seoyeon:suhyun serhiy:serhee seung:soong+sung seunghoon:soongoon severine:sayvereen sevval:shevval
    seyma:shayma seymour:seemor shanice:shuneess shaniqua:shuneeku sharma:shurmu shehu:shayhoo shi:shir
    shira:sheera shirin:sheereen shohei:shoahay shona:shoana shrestha:shraystu shreya:shrayu shukla:shooklu
    shyann:shighan sian:shahn sibusiso:seebooseesoa siddiqui:sidikee+sidikee sidhu:sidoo sidsel:sisel
    signe:seena+signee sikora:sheekora sile:sheela silke:zilka simoes:seemoynsh sinha:sinu sioban:shivawn
    sione:seeoanay siphiwe:sipeeway sipho:seepoa siriporn:sireepawn siti:seetee siu:syoo+seeoo siv:seev
    siwan:shooan sjoerd:shoort sjoukje:showkya sjur:shoor skarsgard:skashgord slawek:swavek slawomir:swavomeer
    slough:slow smirnov:smeernof sneha:snayhu sobczak:sopchak sodhi:soadee sokolowski:sokowofskee
    solveig:soalvay+soalvig song:soong sorcha:suraka soren:sern sourav:sowruv sousa:soaza southwark:suthak
    souza:soaza spela:shpela srdjan:surjan srinivas:shreenivaas srisai:seesigh srivastava:shreevaastuv
    stalbans:sintawlbunz stanislaw:staneeswaf stefan:shtefan+shtefan stefanik:shtefaneek steffen:shtefen
    stephane:stayfan stjohn:sinjin strachan:strawn subramanian:soobrumunyun sudhir:soodeer sujan:soojun
    sumit:soomeet sun:swun sunil:sooneel supaporn:soopaapawn suresh:sooraysh susic:sooshich sven:sfen
    syafiq:shaafeek syahirah:shaaheeraa syed:sighed+sayed symes:sighmz szabo:saboa szabolcs:sabolch
    szewczyk:shefchik szilagyi:silajee szucs:sooch tadeusz:tadayoosh tagaloa:taangaaloaaa tamas:tomash
    tane:taanay tanguy:tongee tanisha:tuneeshu tayyab:tayub teemu:taymoo teignmouth:tinmuth tejas:tayjus
    temitope:temeetoapay tesfaye:tesfaayay teun:tuhn thais:taees thames:temz thanakorn:tanaakawn
    thandiwe:tandeeway thanh:tawn theo:tayoa thiago:chyagoa thibaut:teeboa thierry:tyeree thijs:tighs
    thora:toara tihomir:teehomeer tiit:teet timothee:teemotay titilayo:teeteelighoa tiu:tyoo
    tjahjadi:chaahaadee tjerk:chirk tjitske:chitska toine:twan tomas:tumaws+tomash tor:toor torunn:tooroon
    toth:toat towcester:toaster tran:trun trang:chang trinh:chin tristan:treeston trujillo:trooheeyoa
    truong:troong+churng trygve:trigva tsang:sang tshabalala:chaabaalaalaa tshimanga:chimaangaa
    tsui:choy+tsooee tsvetelina:svetaleena tuan:twun+twaan tudur:tidir tugba:tooba tugce:tooje
    tuiasosopo:tooeeaasoasoapoa tuija:tooya tuilagi:tooeelaangee tuomas:toomas txomin:choameen tyrique:tireek
    uday:ooday ueda:ooaydaa ugur:ooer ulrike:oolreeka umit:oomit una:oona unai:oonigh urquhart:erkert urs:oors
    ursula:erseela utkarsh:ootkursh uwe:oova uxue:ooshway uyen:ooen+oowin uzair:oozayr vangogh:vangoa+vankok
    vanhoutte:vanhowt varun:vuroon vaughan:vawn vazquez:vaskez veerle:vairla vegard:vaygar velasquez:velaskez
    venkataraman:venkutraamun venkatesh:venkutaysh verhoeven:verhoovan verma:varmu vermeulen:vermuhlen
    veronique:vayroneek vijay:veejay villanueva:veeyanwayva villarreal:veeyarayal ville:vila vinay:veenay
    vinicius:veeneeseeoos vogel:foagel voigt:foykt vojtech:voytyek volker:folker vreni:frenee vuk:vook
    wahyu:waahyoo waldegrave:wawlgrayv wanjiku:waanjeekoo wanjiru:waanjeeroo waqar:wukaar warsame:warsaamay
    warwick:worik watanabe:waataanaabay wemyss:weemz wen:wun whaanga:faangaa whetu:fetoo
    wickramasinghe:wikrumusinggu wiebke:veebka wieczorek:vyechorek wieslaw:vyeswaf wietske:veetska
    wijaya:wijighyaa wijesinghe:wijaysinggu wijnand:vighnont wiremu:wirumoo wisniewska:veeshnyefska
    wisniewski:veeshnyefskee wladyslaw:vwadiswaf wojciech:voychek wojcik:voychik woolfardisworthy:woolzeree
    woolwich:woolich worcester:wooster wout:vowt wouter:vowter wriothesley:rizlee+rotslee
    wroblewski:vrooblefskee wuyts:vowts xabier:shabyair xavi:chavee xavier:egzavyay xhesika:jeseeka
    xhoana:joana xiaoming:showming xie:shyeh+sheeay xiomara:seeomara xiong:shyoong+shong xoan:shoaan
    xolani:koalaanee xolisa:koaleesaa xuan:swun+swaan xue:shweh+shway xuereb:shwerep xun:shwun+shoon
    xzavier:zayveeur yael:yayel yagmur:yaamoor yahir:yaheer yan:yen yanez:yanyez yash:yush
    yasmin:yazmin+yazmeen yaw:yow yeon:yun yetunde:yaytoonday yeung:yurng+yung yevgeny:yevgaynee yiannis:yanis
    yiorgos:yorgos ynyr:unir yogesh:yoagaysh yrjo:ewryer yuan:ywen+yooan yue:yweh+yooay yuen:yooen+ywen
    yui:yooee yuki:yookee yulia:yoolya yusupov:yoosoopof yuto:yootoa yvette:eevet yvonne:eevon zajac:zayonts
    zakrzewski:zakshefskee zawadzki:zavatskee zdenek:zdenyek zhen:jun zheng:jung zhi:jir zhong:joong
    zhukov:zhookof zi:dzuh zielinski:zheleenskee ziga:zheega zosia:zosha zou:dzoa zoya:zoayu zsofia:zhofeea
    zsolt:zholt zsombor:zhombor zsuzsanna:zhoozhanna zubizarreta:soobeesareta zuercher:tsewriker
    zuniga:zooneega zuzia:zoozha zweig:tsvighk
    """
}
