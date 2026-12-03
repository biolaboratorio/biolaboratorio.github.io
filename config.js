// Configuração do Biolaboratório - Controle de Insumos.
// Cada unidade tem a sua própria base de dados (um projeto Supabase) e os seus próprios usuários.
// Para incluir uma nova unidade, copie o bloco { ... } da unidade e troque id, nome, URL e chave.
window.INSUMOS_CONFIG = {
  dominioUsuarios: 'usuarios.insumos-sj.app',     // não mude depois de criar contas
  unidades: [
    {
      id: 'upa-sjb',                               // identificador curto, sem espaços nem acentos
      nome: 'UPA São João da Barra',
      supabaseUrl: 'https://nqazbvdlnnrlfhzhvepy.supabase.co',
      supabaseAnonKey: 'sb_publishable_CgzUUA0fFc3EMYCut9jodQ_UuU4MkYC', // chave pública (pode ficar no site; o banco protege os dados)
    },
    // {
    //   id: 'outra-unidade',
    //   nome: 'Nome da outra unidade',
    //   supabaseUrl: 'https://XXXXXXXX.supabase.co',
    //   supabaseAnonKey: 'sb_publishable_...',
    // },
  ],
};
